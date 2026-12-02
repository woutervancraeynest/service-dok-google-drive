require "google/apis/sheets_v4"
require "json"
require_relative "sheet_ranges"

module GoogleWorkspace
  SHEETS_SCOPE = "https://www.googleapis.com/auth/spreadsheets".freeze
  SPREADSHEET_MIME_TYPE = "application/vnd.google-apps.spreadsheet".freeze
  SPREADSHEET_FIELDS = "properties(title,locale,timeZone)," \
                       "sheets(properties(sheetId,title,index,sheetType,hidden,gridProperties))".freeze
  DEFAULT_LOCALE = "nl_BE".freeze
  DEFAULT_TIME_ZONE = "Europe/Brussels".freeze
  MAX_SHEET_READ_CELLS = 10_000
  MAX_SHEET_READ_ROWS = 2_000
  MAX_SHEET_WRITE_CELLS = 5_000
  MAX_SHEET_OPERATIONS = 50
  MAX_SHEET_TABS = 50
  MAX_REPORTED_CELLS = 20
  MAX_RESULT_VALUES = 500
  MAX_DIMENSION_COUNT = 10_000
  REVISION_SETTLE_ATTEMPTS = 3

  # Google Sheets operations, included in Client. Agents address cells with
  # tab names and A1 notation; sheet IDs and grid indices are computed here.
  #
  # Sheets has no writeControl, so the Drive file `version` (incremented on
  # every change) serves as revision_id; writes compare it right before
  # writing and re-read the result afterwards.
  module Sheets
    def create_spreadsheet(name:, parent_id: nil, sheet_titles: nil, locale: nil, time_zone: nil)
      name = required_name(name)
      locale = locale.to_s.strip.empty? ? DEFAULT_LOCALE : locale.to_s.strip
      time_zone = time_zone.to_s.strip.empty? ? DEFAULT_TIME_ZONE : time_zone.to_s.strip
      unless locale.match?(/\A[a-z]{2,3}(_[A-Z]{2})?\z/)
        raise ConfigurationError, "locale must look like nl_BE or en_US."
      end
      unless time_zone.match?(%r{\A[A-Za-z_]+(/[A-Za-z0-9_+\-]+)*\z})
        raise ConfigurationError, "time_zone must be an IANA name such as Europe/Brussels."
      end

      titles = Array(sheet_titles).map { |title| tab_title(title) }
      raise ConfigurationError, "Provide at most #{MAX_SHEET_TABS} tab titles." if titles.length > MAX_SHEET_TABS
      if titles.map(&:downcase).uniq.length != titles.length
        raise ConfigurationError, "Tab titles must be unique."
      end

      parent_id = parent_id.to_s.strip
      parent_id = @root_folder_id if parent_id.empty?
      assert_folder_in_scope!(parent_id)

      file = Google::Apis::DriveV3::File.new(name: name, mime_type: SPREADSHEET_MIME_TYPE, parents: [parent_id])
      created = api_call { @drive.create_file(file, fields: FILE_FIELDS, supports_all_drives: true) }

      meta = spreadsheet_metadata(created.id)
      requests = [{
        "updateSpreadsheetProperties" => {
          "properties" => { "locale" => locale, "timeZone" => time_zone },
          "fields" => "locale,timeZone"
        }
      }]
      if titles.any?
        first = meta[:sheets].first
        requests << {
          "updateSheetProperties" => {
            "properties" => { "sheetId" => first[:sheet_id], "title" => titles.first },
            "fields" => "title"
          }
        }
        titles.drop(1).each { |title| requests << { "addSheet" => { "properties" => { "title" => title } } } }
      end
      begin
        sheets_batch_update(created.id, requests)
      rescue ApiError => e
        warning = "The spreadsheet was created, but setting the locale or tab names failed: #{e.message}"
      end

      meta = spreadsheet_metadata(created.id)
      revision = spreadsheet_revision(created.id)
      serialize_file(created).merge(
        revision_id: revision,
        revision_token: GoogleWorkspace.revision_token(revision),
        locale: meta[:locale],
        time_zone: meta[:time_zone],
        sheets: meta[:sheets].map { |sheet| serialize_sheet(sheet) },
        warnings: warning ? [warning] : nil
      ).compact
    end

    def read_spreadsheet(file_id:, range: nil, sheet: nil, include_formulas: false)
      file = resolve_spreadsheet!(file_id)
      read_spreadsheet_internal(file, range: range, sheet: sheet, include_formulas: include_formulas)
    end

    # Writes a grid of values and formulas starting at the top-left cell of
    # +range+. Null cells are left untouched; "" clears a cell.
    def update_cells(file_id:, range:, values:, required_revision_id:, sheet: nil,
                     replace_existing: false, dry_run: false)
      file = resolve_spreadsheet!(file_id)
      rows_n, cols_n, cell_count = sheet_input { SheetRanges.validate_values!(values, max_cells: MAX_SHEET_WRITE_CELLS) }
      raise ConfigurationError, "range is required, e.g. 'Tab'!B2." if range.to_s.strip.empty?

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      props, target = resolve_target(meta, range, sheet)
      if target[:end_row] && target[:end_col] &&
         (target[:end_row] - target[:start_row] != 1 || target[:end_col] - target[:start_col] != 1) &&
         (target[:end_row] - target[:start_row] != rows_n || target[:end_col] - target[:start_col] != cols_n)
        raise ConfigurationError,
          "values are #{rows_n}×#{cols_n} but range #{range} is " \
          "#{target[:end_row] - target[:start_row]}×#{target[:end_col] - target[:start_col]}. " \
          "Pass only the top-left cell or a range of the same size."
      end

      start_row, start_col = target[:start_row], target[:start_col]
      end_row, end_col = start_row + rows_n, start_col + cols_n
      sheet_input { SheetRanges.column_letter(end_col - 1) }
      region = SheetRanges.to_a1(props[:title], start_row, start_col, end_row, end_col)
      details = { sheet: props[:title], range: region, cells_to_write: cell_count }

      existing = existing_formulas(file.id, props, start_row, start_col, end_row, end_col)
      overwritten = overwritten_cells(values, existing, start_row, start_col)
      if overwritten.any? && !replace_existing
        return sheet_result("cells_not_empty", file, revision, **details,
                            conflict_count: overwritten.length, cells: overwritten.first(MAX_REPORTED_CELLS),
                            message: "#{overwritten.length} target cell(s) already contain different content. " \
                                     "Pass replace_existing: true to overwrite them.")
      end

      expansion = grid_expansion(props, end_row, end_col)
      if dry_run
        return sheet_result("would_update", file, revision, dry_run: true, **details,
                            cells_overwritten: overwritten.length, grid_expansion: expansion_summary(expansion))
      end

      failure = write_values(file, props, values, start_row, start_col, expansion, revision, details)
      return failure if failure

      verified = verify_region(file.id, props[:title], values, start_row, start_col)
      finish_value_write("updated", file, revision, verified, details.merge(
        cells_overwritten: overwritten.length, grid_expansion: expansion_summary(expansion)
      ))
    end

    # Appends rows below the last row that displays content in the covered
    # columns. Formulas that display "" (e.g. =IF(B5="";"";B5*C5)) do not
    # count as content, but they are never overwritten.
    def append_rows(file_id:, rows:, sheet: nil, start_column: nil, required_revision_id: nil,
                    dedup: nil, dry_run: false)
      file = resolve_spreadsheet!(file_id)
      sheet_input { SheetRanges.validate_values!(rows, max_cells: MAX_SHEET_WRITE_CELLS, label: "rows") }
      if (blank = rows.index { |row| row.all? { |cell| SheetRanges.blank?(cell) } })
        raise ConfigurationError, "rows[#{blank}] is empty; every appended row needs at least one value."
      end

      meta = spreadsheet_metadata(file.id)
      props, = resolve_target(meta, nil, sheet)
      start_col = start_column.to_s.strip.empty? ? 0 : sheet_input { SheetRanges.column_index(start_column) }
      cols_n = rows.map(&:length).max
      end_col = start_col + cols_n
      sheet_input { SheetRanges.column_letter(end_col - 1) }
      dedup = normalize_dedup(dedup, start_col, end_col)

      revision = spreadsheet_revision(file.id)
      existing = if start_col < props[:columns]
        read_values(file.id, [SheetRanges.to_a1(props[:title], 0, start_col, nil, [end_col, props[:columns]].min)],
                    "FORMATTED_VALUE").first
      else
        []
      end
      last_row = (existing.rindex { |row| row.any? { |cell| !SheetRanges.blank?(cell) } } || -1) + 1

      kept, duplicates = split_duplicates(rows, existing, dedup, start_col)
      revision_given = !required_revision_id.to_s.strip.empty?
      if revision_given && !GoogleWorkspace.revision_matches?(required_revision_id, revision) && kept.any?
        return sheet_result("revision_conflict", file, revision, expected_revision_id: required_revision_id.to_s.strip,
                            message: "The spreadsheet changed since it was read. Read it again and use the new revision_token.")
      end
      if kept.empty?
        return sheet_result("duplicate", file, revision, sheet: props[:title], skipped_duplicates: duplicates,
                            message: "Every row already exists according to the dedup rule; nothing was written.")
      end

      start_row = last_row
      end_row = start_row + kept.length
      region = SheetRanges.to_a1(props[:title], start_row, start_col, end_row, end_col)
      details = {
        sheet: props[:title], range: region, first_row: start_row + 1, last_row: end_row,
        rows_appended: kept.length, skipped_duplicates: duplicates.any? ? duplicates : nil
      }
      occupied = overwritten_cells(kept, existing_formulas(file.id, props, start_row, start_col, end_row, end_col),
                                   start_row, start_col)
      if occupied.any?
        return sheet_result("cells_not_empty", file, revision, **details,
                            conflict_count: occupied.length, cells: occupied.first(MAX_REPORTED_CELLS),
                            message: "The target row already has formulas or content in #{occupied.length} cell(s). " \
                                     "Pass null for those columns to keep them, or use google_update_cells.")
      end

      expansion = grid_expansion(props, end_row, end_col)
      if dry_run
        return sheet_result("would_append", file, revision, dry_run: true, **details,
                            grid_expansion: expansion_summary(expansion))
      end

      failure = write_values(file, props, kept, start_row, start_col, expansion, revision, details)
      return failure if failure

      verified = verify_region(file.id, props[:title], kept, start_row, start_col)
      finish_value_write("appended", file, revision, verified,
                         details.merge(grid_expansion: expansion_summary(expansion)))
    end

    # Applies one or more format specs: [{ range:, bold:, background_color:, ... }].
    def format_ranges(file_id:, formats:, required_revision_id:)
      file = resolve_spreadsheet!(file_id)
      unless formats.is_a?(Array) && formats.any? && formats.length <= MAX_SHEET_OPERATIONS
        raise ConfigurationError, "Provide between 1 and #{MAX_SHEET_OPERATIONS} format specs."
      end

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      ranges = []
      requests = formats.each_with_index.flat_map do |spec, i|
        raise ConfigurationError, "formats[#{i}] must be an object." unless spec.is_a?(Hash)
        raise ConfigurationError, "formats[#{i}].range is required." if spec["range"].to_s.strip.empty?

        props, target = resolve_target(meta, spec["range"], spec["sheet"])
        ranges << SheetRanges.range_a1(props[:title], target)
        sheet_input("formats[#{i}]") { SheetRanges.format_requests(SheetRanges.grid_range(props[:sheet_id], target), spec) }
      end

      apply_batch(file, revision, requests, status: "formatted", ranges: ranges, request_count: requests.length)
    end

    def modify_sheet_structure(file_id:, operations:, required_revision_id:, dry_run: false)
      file = resolve_spreadsheet!(file_id)
      validate_operations!(operations)

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      state = meta[:sheets].to_h { |sheet| [sheet[:sheet_id], sheet.dup] }
      planned = []
      requests = operations.each_with_index.map do |op, i|
        request, description = sheet_input("operations[#{i}]") { structure_request(meta, state, op) }
        planned << { type: op["type"], description: description }
        request
      end

      if dry_run
        return sheet_result("would_modify", file, revision, dry_run: true, operations: planned)
      end

      apply_batch(file, revision, requests, status: "modified", operations: planned) do |after|
        { sheets: after[:sheets].map { |sheet| serialize_sheet(sheet) } }
      end
    end

    def manage_sheet_tabs(file_id:, operations:, required_revision_id:)
      file = resolve_spreadsheet!(file_id)
      validate_operations!(operations)

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      tabs = meta[:sheets].map(&:dup)
      planned = []
      requests = operations.each_with_index.map do |op, i|
        request, description = sheet_input("operations[#{i}]") { tab_request(tabs, op) }
        planned << { type: op["type"], description: description }
        request
      end

      apply_batch(file, revision, requests, status: "modified", operations: planned) do |after|
        { sheets: after[:sheets].map { |sheet| serialize_sheet(sheet) } }
      end
    end

    def set_data_validation(file_id:, range:, rule_type:, required_revision_id:, sheet: nil, values: nil,
                            strict: true, show_dropdown: true, input_message: nil)
      file = resolve_spreadsheet!(file_id)
      raise ConfigurationError, "range is required, e.g. 'Tab'!C2:C100." if range.to_s.strip.empty?

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      props, target = resolve_target(meta, range, sheet)
      source = nil
      if rule_type.to_s == "list_from_range"
        source_range = Array(values).first.to_s.sub(/\A=/, "")
        raise ConfigurationError, "list_from_range needs values: [\"'Tab'!A2:A20\"]." if source_range.strip.empty?

        source_props, source_target = resolve_target(meta, source_range, nil)
        source = SheetRanges.range_a1(source_props[:title], source_target)
      end

      rule = sheet_input do
        SheetRanges.validation_rule(rule_type, values: values, strict: strict, show_dropdown: show_dropdown,
                                               input_message: input_message, source_a1: source)
      end
      request = { "setDataValidation" => { "range" => SheetRanges.grid_range(props[:sheet_id], target), "rule" => rule }.compact }

      apply_batch(file, revision, [request], status: rule ? "validation_set" : "validation_cleared",
                                             range: SheetRanges.range_a1(props[:title], target), rule_type: rule_type.to_s)
    end

    def sort_range(file_id:, range:, sort_by:, required_revision_id:, sheet: nil, has_header: false)
      file = resolve_spreadsheet!(file_id)
      raise ConfigurationError, "range is required, e.g. 'Tab'!A1:F50." if range.to_s.strip.empty?
      unless sort_by.is_a?(Array) && sort_by.any? && sort_by.length <= 5
        raise ConfigurationError, "sort_by must list 1 to 5 columns, e.g. [{\"column\": \"C\", \"order\": \"asc\"}]."
      end

      revision, conflict = guard_revision(file, required_revision_id)
      return conflict if conflict

      meta = spreadsheet_metadata(file.id)
      props, target = resolve_target(meta, range, sheet)
      target = target.merge(start_row: target[:start_row] + 1) if has_header
      if target[:end_row] && target[:start_row] >= target[:end_row]
        raise ConfigurationError, "The range contains no rows to sort."
      end

      specs = sort_by.each_with_index.map do |spec, i|
        raise ConfigurationError, "sort_by[#{i}] must be an object with column and order." unless spec.is_a?(Hash)

        col = sheet_input("sort_by[#{i}]") { SheetRanges.column_index(spec["column"]) }
        if col < target[:start_col] || (target[:end_col] && col >= target[:end_col])
          raise ConfigurationError, "sort_by[#{i}].column #{spec['column']} is outside the range."
        end
        order = sheet_input("sort_by[#{i}]") do
          SheetRanges.lookup({ "asc" => "ASCENDING", "desc" => "DESCENDING" }, spec.fetch("order", "asc"), "order")
        end
        { "dimensionIndex" => col, "sortOrder" => order }
      end

      request = { "sortRange" => { "range" => SheetRanges.grid_range(props[:sheet_id], target), "sortSpecs" => specs } }
      apply_batch(file, revision, [request], status: "sorted", range: SheetRanges.range_a1(props[:title], target))
    end

    private

    def sheets_service
      @sheets ||= build_sheets_service
    end

    def build_sheets_service
      service = Google::Apis::SheetsV4::SheetsService.new
      service.authorization = build_credentials
      service
    end

    def resolve_spreadsheet!(file_id)
      file = resolve_file_in_scope!(file_id)
      unless file.mime_type == SPREADSHEET_MIME_TYPE
        raise ConfigurationError, "#{file.name} is not a Google Sheets spreadsheet."
      end

      file
    end

    def read_spreadsheet_internal(file, range: nil, sheet: nil, include_formulas: false)
      revision = spreadsheet_revision(file.id)
      meta = spreadsheet_metadata(file.id)
      targets = if range.to_s.strip.empty? && sheet.to_s.strip.empty?
        meta[:sheets].select { |props| props[:type] == "GRID" }.map { |props| [props, nil] }
      else
        [resolve_target(meta, range, sheet)]
      end

      reads = targets.map { |props, target| bounded_read(props, target) }
      formatted = reads.any? ? read_values(file.id, reads.map { |r| r[:a1] }, "FORMATTED_VALUE") : []
      formulas = include_formulas && reads.any? ? read_values(file.id, reads.map { |r| r[:a1] }, "FORMULA") : []

      budget = MAX_SHEET_READ_CELLS
      truncated_any = false
      data = reads.each_with_index.map do |read, i|
        rows = formatted[i] || []
        kept = []
        rows.each do |row|
          break if budget - row.length < 0

          budget -= row.length
          kept << row
        end
        truncated = kept.length < rows.length || read[:truncated]
        truncated_any ||= truncated
        width = kept.map(&:length).max.to_i
        entry = {
          sheet: read[:title],
          start_cell: SheetRanges.cell_a1(read[:start_row], read[:start_col]),
          range: kept.empty? ? nil : SheetRanges.to_a1(read[:title], read[:start_row], read[:start_col],
                                                       read[:start_row] + kept.length, read[:start_col] + [width, 1].max),
          row_count: kept.length,
          values: kept,
          truncated: truncated
        }
        entry[:formulas] = (formulas[i] || []).first(kept.length) if include_formulas
        if truncated
          next_row = read[:start_row] + kept.length
          entry[:next_range] = SheetRanges.to_a1(read[:title], next_row, read[:start_col],
                                                 [next_row + MAX_SHEET_READ_ROWS, read[:grid_rows]].min, read[:end_col])
        end
        entry.compact
      end

      {
        id: file.id,
        name: file.name,
        mime_type: file.mime_type,
        revision_id: revision,
        revision_token: GoogleWorkspace.revision_token(revision),
        title: meta[:title],
        locale: meta[:locale],
        time_zone: meta[:time_zone],
        web_view_link: file.web_view_link,
        sheets: meta[:sheets].map { |props| serialize_sheet(props) },
        data: data,
        truncated: truncated_any
      }.compact
    end

    def bounded_read(props, target)
      target ||= { start_row: 0, start_col: 0, end_row: nil, end_col: nil }
      if target[:start_row] >= props[:rows] || target[:start_col] >= props[:columns]
        raise ConfigurationError,
          "The range is outside tab '#{props[:title]}' (#{props[:rows]} rows × #{props[:columns]} columns)."
      end

      wanted_end = [target[:end_row] || props[:rows], props[:rows]].min
      end_row = [wanted_end, target[:start_row] + MAX_SHEET_READ_ROWS].min
      end_col = [target[:end_col] || props[:columns], props[:columns]].min
      {
        title: props[:title],
        a1: SheetRanges.to_a1(props[:title], target[:start_row], target[:start_col], end_row, end_col),
        start_row: target[:start_row],
        start_col: target[:start_col],
        end_col: end_col,
        grid_rows: props[:rows],
        truncated: wanted_end > end_row
      }
    end

    def spreadsheet_metadata(file_id)
      spreadsheet = api_call { sheets_service.get_spreadsheet(file_id, fields: SPREADSHEET_FIELDS) }
      {
        title: spreadsheet.properties&.title,
        locale: spreadsheet.properties&.locale,
        time_zone: spreadsheet.properties&.time_zone,
        sheets: Array(spreadsheet.sheets).map do |sheet|
          props = sheet.properties
          grid = props.grid_properties
          {
            sheet_id: props.sheet_id.to_i,
            title: props.title,
            index: props.index.to_i,
            type: props.sheet_type || "GRID",
            rows: grid&.row_count.to_i,
            columns: grid&.column_count.to_i,
            frozen_rows: grid&.frozen_row_count.to_i,
            frozen_columns: grid&.frozen_column_count.to_i,
            hidden: props.hidden == true
          }
        end.sort_by { |props| props[:index] }
      }
    end

    def serialize_sheet(props)
      {
        title: props[:title],
        index: props[:index],
        type: props[:type] == "GRID" ? nil : props[:type],
        rows: props[:rows],
        columns: props[:columns],
        frozen_rows: props[:frozen_rows].to_i.positive? ? props[:frozen_rows] : nil,
        frozen_columns: props[:frozen_columns].to_i.positive? ? props[:frozen_columns] : nil,
        hidden: props[:hidden] ? true : nil
      }.compact
    end

    def spreadsheet_revision(file_id)
      api_call { @drive.get_file(file_id, fields: "id,version", supports_all_drives: true) }.version.to_s
    end

    # Drive may report the new version slightly after a Sheets write.
    # Returns [revision, warning].
    def settled_revision(file_id, before)
      REVISION_SETTLE_ATTEMPTS.times do |attempt|
        current = spreadsheet_revision(file_id)
        return [current, nil] if current != before

        pause(0.5 * (attempt + 1))
      end
      current = spreadsheet_revision(file_id)
      return [current, nil] if current != before

      [current, "Google Drive did not report a new revision yet. Read the spreadsheet again before the next write."]
    end

    def pause(seconds)
      sleep(seconds)
    end

    def guard_revision(file, required_revision_id)
      given = required_revision_id.to_s.strip
      if given.empty?
        raise ConfigurationError,
          "required_revision_id is required. Read the spreadsheet with google_read_spreadsheet and pass its revision_token."
      end

      current = spreadsheet_revision(file.id)
      return [current, nil] if GoogleWorkspace.revision_matches?(given, current)

      [current, sheet_result("revision_conflict", file, current, expected_revision_id: given,
                             message: "The spreadsheet changed since it was read. Read it again and use the new revision_token.")]
    end

    def resolve_target(meta, range, sheet)
      parsed = range.to_s.strip.empty? ? nil : sheet_input { SheetRanges.parse(range) }
      title = parsed&.dig(:sheet)
      sheet = sheet.to_s.strip
      if title && !sheet.empty? && !title.strip.casecmp?(sheet)
        raise ConfigurationError, "The range names tab '#{title}' but sheet is '#{sheet}'."
      end
      title ||= sheet unless sheet.empty?

      props = if title
        find_sheet(meta, title)
      elsif meta[:sheets].length == 1
        meta[:sheets].first
      else
        raise ConfigurationError,
          "This spreadsheet has several tabs (#{tab_list(meta)}). Name the tab with sheet or as 'Tab'!A1."
      end
      unless props[:type] == "GRID"
        raise ConfigurationError, "Tab '#{props[:title]}' is not a grid sheet and cannot be edited."
      end

      [props, parsed]
    end

    def find_sheet(meta, title)
      exact = meta[:sheets].find { |props| props[:title] == title }
      return exact if exact

      loose = meta[:sheets].select { |props| props[:title].to_s.strip.casecmp?(title.to_s.strip) }
      return loose.first if loose.length == 1

      raise ConfigurationError, "Tab '#{title}' was not found. Tabs: #{tab_list(meta)}."
    end

    def tab_list(meta)
      meta[:sheets].map { |props| "'#{props[:title]}'" }.join(", ")
    end

    def tab_title(title)
      value = title.to_s.strip
      raise ConfigurationError, "Tab titles must be non-empty." if value.empty?
      raise ConfigurationError, "Tab titles may not exceed 100 characters." if value.length > 100
      raise ConfigurationError, "Tab titles may not contain [ ] * ? / \\ or :." if value.match?(%r{[\[\]*?/\\:]})

      value
    end

    def read_values(file_id, ranges, render)
      response = api_call do
        sheets_service.batch_get_spreadsheet_values(
          file_id, ranges: ranges, value_render_option: render, date_time_render_option: "FORMATTED_STRING"
        )
      end
      Array(response.value_ranges).map { |value_range| value_range.values || [] }
    end

    def overwritten_cells(values, existing, start_row, start_col)
      cells = []
      values.each_with_index do |row, r|
        row.each_with_index do |cell, c|
          next if cell.nil?

          current = existing.dig(r, c)
          next if SheetRanges.blank?(current) || SheetRanges.compare(cell, current) == :match

          cells << { cell: SheetRanges.cell_a1(start_row + r, start_col + c), current: current, new: cell }
        end
      end
      cells
    end

    def grid_expansion(props, end_row, end_col)
      {
        sheet_id: props[:sheet_id],
        rows: [end_row - props[:rows], 0].max,
        columns: [end_col - props[:columns], 0].max
      }
    end

    def expansion_summary(expansion)
      return nil if expansion[:rows].zero? && expansion[:columns].zero?

      { rows_added: expansion[:rows], columns_added: expansion[:columns] }
    end

    def expansion_requests(expansion)
      %i[rows columns].filter_map do |key|
        next if expansion[key].zero?

        {
          "appendDimension" => {
            "sheetId" => expansion[:sheet_id],
            "dimension" => key == :rows ? "ROWS" : "COLUMNS",
            "length" => expansion[key]
          }
        }
      end
    end

    def existing_formulas(file_id, props, start_row, start_col, end_row, end_col)
      return [] if start_row >= props[:rows] || start_col >= props[:columns]

      in_grid = SheetRanges.to_a1(props[:title], start_row, start_col,
                                  [end_row, props[:rows]].min, [end_col, props[:columns]].min)
      read_values(file_id, [in_grid], "FORMULA").first
    end

    # Returns nil on success, or a write_failed result.
    def write_values(file, props, values, start_row, start_col, expansion, revision, details)
      grid_requests = expansion_requests(expansion)
      if grid_requests.any?
        begin
          sheets_batch_update(file.id, grid_requests)
        rescue ApiError => e
          return sheet_result("write_failed", file, revision, **details, phase: "grid_expansion",
                              message: "#{e.message} Nothing was changed.")
        end
      end

      data = SheetRanges.value_segments(values, start_row, start_col).map do |segment|
        {
          "range" => SheetRanges.to_a1(props[:title], segment[:row], segment[:col],
                                       segment[:row] + 1, segment[:col] + segment[:values].length),
          "majorDimension" => "ROWS",
          "values" => [segment[:values]]
        }
      end
      body = Google::Apis::SheetsV4::BatchUpdateValuesRequest.from_json(
        { "valueInputOption" => "USER_ENTERED", "data" => data }.to_json
      )
      sheets_write { sheets_service.batch_update_values(file.id, body) }
      nil
    rescue ApiError => e
      sheet_result("write_failed", file, spreadsheet_revision(file.id), written: grid_requests.any?, **details,
                   phase: "write", grid_expansion: grid_requests.any? ? expansion_summary(expansion) : nil,
                   message: "#{e.message} No cell values were written.")
    end

    def verify_region(file_id, title, values, start_row, start_col)
      rows_n = values.length
      cols_n = values.map(&:length).max
      a1 = SheetRanges.to_a1(title, start_row, start_col, start_row + rows_n, start_col + cols_n)
      formulas = read_values(file_id, [a1], "FORMULA").first
      formatted = read_values(file_id, [a1], "FORMATTED_VALUE").first

      mismatches = []
      errors = []
      converted = 0
      checked = 0
      values.each_with_index do |row, r|
        row.each_with_index do |cell, c|
          next if cell.nil?

          checked += 1
          actual = formulas.dig(r, c)
          shown = formatted.dig(r, c)
          address = SheetRanges.cell_a1(start_row + r, start_col + c)
          case SheetRanges.compare(cell, actual)
          when :mismatch then mismatches << { cell: address, expected: cell, actual: actual }
          when :converted then converted += 1
          end
          if SheetRanges.formula_error?(shown)
            errors << { cell: address, formula: actual, value: shown }
          elsif SheetRanges.formula?(cell) && SheetRanges.formula?(shown)
            errors << { cell: address, formula: cell, value: shown,
                        message: "The formula is stored as text; the cell probably has a text number format." }
          end
        end
      end

      {
        verification: {
          ok: mismatches.empty?,
          checked_cells: checked,
          converted_cells: converted,
          mismatches: mismatches.first(MAX_REPORTED_CELLS)
        },
        formula_errors: errors.first(MAX_REPORTED_CELLS),
        values: rows_n * cols_n <= MAX_RESULT_VALUES ? formatted : nil
      }
    end

    def finish_value_write(status, file, revision, verified, details)
      ok = verified[:verification][:ok]
      new_revision, warning = settled_revision(file.id, revision)
      sheet_result(
        ok ? status : "verification_failed", file, new_revision,
        written: true, **details, verification: verified[:verification], warnings: warning ? [warning] : nil,
        formula_errors: verified[:formula_errors].any? ? verified[:formula_errors] : nil,
        values: verified[:values],
        message: ok ? nil : "Some cells do not contain the written value; see verification.mismatches."
      )
    end

    def normalize_dedup(dedup, start_col, end_col)
      return nil unless dedup.is_a?(Hash)

      match = dedup["match"].to_s
      return nil if match.empty? || match == "none"
      raise ConfigurationError, "dedup.match must be date, exact or none." unless %w[date exact].include?(match)

      col = sheet_input("dedup") { SheetRanges.column_index(dedup["column"] || SheetRanges.column_letter(start_col)) }
      unless col >= start_col && col < end_col
        raise ConfigurationError, "dedup.column must be one of the appended columns."
      end

      { column: col, match: match }
    end

    def split_duplicates(rows, existing, dedup, start_col)
      return [rows, []] unless dedup

      offset = dedup[:column] - start_col
      seen = existing.map { |row| row[offset] }
      kept = []
      duplicates = []
      rows.each_with_index do |row, i|
        value = row[offset]
        if !SheetRanges.blank?(value) && seen.any? { |other| dedup_equal?(other, value, dedup[:match]) }
          duplicates << { row_index: i, value: value }
        else
          kept << row
          seen << value
        end
      end
      [kept, duplicates]
    end

    def dedup_equal?(a, b, match)
      return false if SheetRanges.blank?(a) || SheetRanges.blank?(b)

      if match == "date"
        left = DocTables.normalize_date(a.to_s)
        right = DocTables.normalize_date(b.to_s)
        left && left == right
      else
        a.to_s.strip == b.to_s.strip
      end
    end

    def validate_operations!(operations)
      unless operations.is_a?(Array) && operations.any? && operations.length <= MAX_SHEET_OPERATIONS
        raise ConfigurationError, "Provide between 1 and #{MAX_SHEET_OPERATIONS} operations."
      end
      operations.each_with_index do |op, i|
        unless op.is_a?(Hash) && !op["type"].to_s.empty?
          raise ConfigurationError, "operations[#{i}] must be an object with a type."
        end
      end
    end

    # Operations are applied in order; later operations see the grid as
    # changed by earlier ones, so +state+ tracks sizes along the way.
    def structure_request(meta, state, op)
      type = op["type"].to_s
      if %w[merge unmerge].include?(type)
        raise SheetRanges::Error, "range is required." if op["range"].to_s.strip.empty?

        props, target = resolve_target(meta, op["range"], op["sheet"])
        grid = SheetRanges.grid_range(props[:sheet_id], target)
        label = SheetRanges.range_a1(props[:title], target)
        return [{ "mergeCells" => { "range" => grid, "mergeType" => SheetRanges.merge_type(op["merge_type"]) } },
                "merge #{label}"] if type == "merge"

        return [{ "unmergeCells" => { "range" => grid } }, "unmerge #{label}"]
      end

      props, = resolve_target(meta, nil, op["sheet"])
      sheet = state.fetch(props[:sheet_id])
      tab = "'#{sheet[:title]}'"

      case type
      when "insert_rows"
        before = dimension_int(op, "before_row", min: 1, max: sheet[:rows] + 1)
        count = dimension_int(op, "count", default: 1)
        sheet[:rows] += count
        [insert_dimension(sheet, "ROWS", before - 1, count), "insert #{count} row(s) before row #{before} on #{tab}"]
      when "delete_rows"
        start = dimension_int(op, "start_row", min: 1, max: sheet[:rows])
        count = dimension_int(op, "count", default: 1, max: sheet[:rows] - start + 1)
        raise SheetRanges::Error, "A tab must keep at least one row." if count >= sheet[:rows]

        sheet[:rows] -= count
        [delete_dimension(sheet, "ROWS", start - 1, count), "delete rows #{start}-#{start + count - 1} on #{tab}"]
      when "insert_columns"
        before = column_param(op, "before_column", max: sheet[:columns])
        count = dimension_int(op, "count", default: 1)
        sheet[:columns] += count
        [insert_dimension(sheet, "COLUMNS", before, count),
         "insert #{count} column(s) before column #{SheetRanges.column_letter(before)} on #{tab}"]
      when "delete_columns"
        start = column_param(op, "start_column", max: sheet[:columns] - 1)
        count = dimension_int(op, "count", default: 1, max: sheet[:columns] - start)
        raise SheetRanges::Error, "A tab must keep at least one column." if count >= sheet[:columns]

        sheet[:columns] -= count
        [delete_dimension(sheet, "COLUMNS", start, count),
         "delete columns #{SheetRanges.column_letter(start)}-#{SheetRanges.column_letter(start + count - 1)} on #{tab}"]
      when "set_column_width", "auto_resize_columns"
        start = column_param(op, "start_column", max: sheet[:columns] - 1)
        count = dimension_int(op, "count", default: 1, max: sheet[:columns] - start)
        columns = "#{SheetRanges.column_letter(start)}-#{SheetRanges.column_letter(start + count - 1)}"
        if type == "auto_resize_columns"
          [auto_resize(sheet, "COLUMNS", start, count), "auto-resize columns #{columns} on #{tab}"]
        else
          width = dimension_int(op, "width", min: 1, max: 2000)
          [dimension_size(sheet, "COLUMNS", start, count, width), "set columns #{columns} to #{width}px on #{tab}"]
        end
      when "set_row_height", "auto_resize_rows"
        start = dimension_int(op, "start_row", min: 1, max: sheet[:rows])
        count = dimension_int(op, "count", default: 1, max: sheet[:rows] - start + 1)
        rows = "#{start}-#{start + count - 1}"
        if type == "auto_resize_rows"
          [auto_resize(sheet, "ROWS", start - 1, count), "auto-resize rows #{rows} on #{tab}"]
        else
          height = dimension_int(op, "height", min: 1, max: 2000)
          [dimension_size(sheet, "ROWS", start - 1, count, height), "set rows #{rows} to #{height}px on #{tab}"]
        end
      when "freeze"
        unless op.key?("rows") || op.key?("columns")
          raise SheetRanges::Error, "freeze needs rows and/or columns (0 unfreezes)."
        end

        grid = {}
        fields = []
        if op.key?("rows")
          grid["frozenRowCount"] = dimension_int(op, "rows", min: 0, max: [sheet[:rows] - 1, 0].max)
          fields << "gridProperties.frozenRowCount"
        end
        if op.key?("columns")
          grid["frozenColumnCount"] = dimension_int(op, "columns", min: 0, max: [sheet[:columns] - 1, 0].max)
          fields << "gridProperties.frozenColumnCount"
        end
        [{ "updateSheetProperties" => {
          "properties" => { "sheetId" => sheet[:sheet_id], "gridProperties" => grid },
          "fields" => fields.join(",")
        } }, "freeze #{grid.map { |k, v| "#{v} #{k.include?('Row') ? 'row(s)' : 'column(s)'}" }.join(' and ')} on #{tab}"]
      else
        raise SheetRanges::Error,
          "Unknown type '#{type}'. Use insert_rows, delete_rows, insert_columns, delete_columns, set_column_width, " \
          "set_row_height, auto_resize_columns, auto_resize_rows, freeze, merge or unmerge."
      end
    end

    def dimension_int(op, key, min: 1, max: MAX_DIMENSION_COUNT, default: nil)
      value = op.fetch(key, default)
      raise SheetRanges::Error, "#{key} is required." if value.nil?
      unless value.is_a?(Integer) && value >= min && value <= [max, MAX_DIMENSION_COUNT].min
        raise SheetRanges::Error, "#{key} must be an integer from #{min} to #{[max, MAX_DIMENSION_COUNT].min}."
      end

      value
    end

    def column_param(op, key, max:)
      raise SheetRanges::Error, "#{key} is required (a column letter such as C)." if op[key].to_s.strip.empty?

      index = SheetRanges.column_index(op[key])
      raise SheetRanges::Error, "#{key} #{op[key]} is outside the tab." if index > max

      index
    end

    def dimension_range(sheet, dimension, start, count)
      { "sheetId" => sheet[:sheet_id], "dimension" => dimension, "startIndex" => start, "endIndex" => start + count }
    end

    def insert_dimension(sheet, dimension, start, count)
      { "insertDimension" => { "range" => dimension_range(sheet, dimension, start, count), "inheritFromBefore" => start.positive? } }
    end

    def delete_dimension(sheet, dimension, start, count)
      { "deleteDimension" => { "range" => dimension_range(sheet, dimension, start, count) } }
    end

    def auto_resize(sheet, dimension, start, count)
      { "autoResizeDimensions" => { "dimensions" => dimension_range(sheet, dimension, start, count) } }
    end

    def dimension_size(sheet, dimension, start, count, pixels)
      {
        "updateDimensionProperties" => {
          "range" => dimension_range(sheet, dimension, start, count),
          "properties" => { "pixelSize" => pixels },
          "fields" => "pixelSize"
        }
      }
    end

    def tab_request(tabs, op)
      type = op["type"].to_s
      lookup = { sheets: tabs }

      case type
      when "add"
        title = unique_tab_title(tabs, op["title"])
        sheet_id = new_sheet_id(tabs)
        properties = { "sheetId" => sheet_id, "title" => title }
        properties["index"] = dimension_int(op, "index", min: 0, max: tabs.length) if op.key?("index")
        grid = {}
        grid["rowCount"] = dimension_int(op, "rows", max: 100_000) if op.key?("rows")
        grid["columnCount"] = dimension_int(op, "columns", max: 1_000) if op.key?("columns")
        properties["gridProperties"] = grid if grid.any?
        properties["tabColor"] = SheetRanges.color(op["tab_color"]) if op["tab_color"]
        tabs << { sheet_id: sheet_id, title: title, type: "GRID" }
        [{ "addSheet" => { "properties" => properties } }, "add tab '#{title}'"]
      when "rename"
        sheet = find_sheet(lookup, required_param(op, "sheet"))
        title = unique_tab_title(tabs.reject { |tab| tab.equal?(sheet) }, op["new_title"])
        old = sheet[:title]
        sheet[:title] = title
        [{ "updateSheetProperties" => { "properties" => { "sheetId" => sheet[:sheet_id], "title" => title },
                                        "fields" => "title" } }, "rename tab '#{old}' to '#{title}'"]
      when "duplicate"
        sheet = find_sheet(lookup, required_param(op, "sheet"))
        title = unique_tab_title(tabs, op["new_title"])
        sheet_id = new_sheet_id(tabs)
        request = { "sourceSheetId" => sheet[:sheet_id], "newSheetId" => sheet_id, "newSheetName" => title }
        request["insertSheetIndex"] = dimension_int(op, "index", min: 0, max: tabs.length) if op.key?("index")
        tabs << { sheet_id: sheet_id, title: title, type: sheet[:type] }
        [{ "duplicateSheet" => request }, "duplicate tab '#{sheet[:title]}' as '#{title}'"]
      when "delete"
        sheet = find_sheet(lookup, required_param(op, "sheet"))
        if tabs.count { |tab| tab[:type] == "GRID" && !tab.equal?(sheet) }.zero?
          raise SheetRanges::Error, "The last tab of a spreadsheet cannot be deleted."
        end

        tabs.delete_if { |tab| tab.equal?(sheet) }
        [{ "deleteSheet" => { "sheetId" => sheet[:sheet_id] } }, "delete tab '#{sheet[:title]}'"]
      when "move"
        sheet = find_sheet(lookup, required_param(op, "sheet"))
        index = dimension_int(op, "index", min: 0, max: tabs.length - 1)
        [{ "updateSheetProperties" => { "properties" => { "sheetId" => sheet[:sheet_id], "index" => index },
                                        "fields" => "index" } }, "move tab '#{sheet[:title]}' to position #{index}"]
      when "set_tab_color"
        sheet = find_sheet(lookup, required_param(op, "sheet"))
        color = op["color"].to_s.strip.empty? ? nil : SheetRanges.color(op["color"])
        [{ "updateSheetProperties" => { "properties" => { "sheetId" => sheet[:sheet_id], "tabColor" => color }.compact,
                                        "fields" => "tabColor" } },
         color ? "set tab colour of '#{sheet[:title]}' to #{op['color']}" : "clear tab colour of '#{sheet[:title]}'"]
      else
        raise SheetRanges::Error, "Unknown type '#{type}'. Use add, rename, duplicate, delete, move or set_tab_color."
      end
    rescue ConfigurationError => e
      raise SheetRanges::Error, e.message
    end

    def required_param(op, key)
      value = op[key].to_s.strip
      raise SheetRanges::Error, "#{key} is required." if value.empty?

      value
    end

    def unique_tab_title(tabs, title)
      value = tab_title(title)
      if tabs.any? { |tab| tab[:title].to_s.casecmp?(value) }
        raise SheetRanges::Error, "A tab named '#{value}' already exists."
      end

      value
    end

    def new_sheet_id(tabs)
      used = tabs.map { |tab| tab[:sheet_id] }
      loop do
        id = rand(1_000_000..2_000_000_000)
        return id unless used.include?(id)
      end
    end

    def apply_batch(file, revision, requests, status:, **details)
      begin
        sheets_batch_update(file.id, requests)
      rescue ApiError => e
        return sheet_result("write_failed", file, spreadsheet_revision(file.id), **details,
                            message: "#{e.message} Nothing was changed.")
      end

      extra = block_given? ? yield(spreadsheet_metadata(file.id)) : {}
      new_revision, warning = settled_revision(file.id, revision)
      sheet_result(status, file, new_revision, written: true, **details, **extra, warnings: warning ? [warning] : nil)
    end

    # Batch updates are atomic: either every request applies or none.
    def sheets_batch_update(file_id, requests)
      body = Google::Apis::SheetsV4::BatchUpdateSpreadsheetRequest.from_json({ "requests" => requests }.to_json)
      sheets_write { sheets_service.batch_update_spreadsheet(file_id, body) }
    end

    # Single attempt: retrying a non-idempotent write (insert rows) could
    # apply it twice. Google's error text is returned so agents can fix
    # invalid patterns or formulas.
    def sheets_write
      yield
    rescue Google::Apis::AuthorizationError
      raise AuthenticationError
    rescue Google::Apis::RateLimitError, Google::Apis::ServerError => e
      raise ApiError, "Google Sheets is temporarily unavailable (#{e.status_code}). Read the spreadsheet before retrying."
    rescue Google::Apis::ClientError => e
      raise ApiError, "Google Sheets rejected the request (#{e.status_code}): #{e.message.to_s[0, 300]}"
    end

    def sheet_input(prefix = nil)
      yield
    rescue SheetRanges::Error => e
      raise ConfigurationError, prefix ? "#{prefix}: #{e.message}" : e.message
    end

    def sheet_result(status, file, revision_id, written: false, **extra)
      {
        status: status,
        file_id: file.id,
        written: written,
        revision_id: revision_id,
        revision_token: GoogleWorkspace.revision_token(revision_id)
      }.merge(extra.compact)
    end
  end
end
