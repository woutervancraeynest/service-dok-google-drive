require "json"
require "ostruct"
require "google/apis/sheets_v4"

# In-memory Google Sheets model for specs.
#
# Receives real Sheets API request objects, round-trips them through JSON
# (so request serialisation is exercised) and applies the supported
# operations to a sparse cell grid. Mimics Google's behaviour where it
# matters: ranges outside the grid are rejected, value reads trim trailing
# empty rows and cells (a formula displaying "" is not empty), USER_ENTERED numeric text becomes a number, and
# every change bumps the Drive file version.
#
#   model = FakeSheetsModel.new("Offerte" => [["Omschrijving", "Bedrag"], ["Werk", 100]])
#   model.computed["=B2*21%"] = "21"   # displayed value of a formula
class FakeSheetsModel
  attr_reader :version, :batch_requests, :value_writes, :locale, :time_zone, :computed

  def initialize(tabs = { "Sheet1" => [] }, rows: 1000, columns: 26, title: "Spreadsheet", locale: "en_US")
    @title = title
    @locale = locale
    @time_zone = "America/New_York"
    @version = 1
    @batch_requests = []
    @value_writes = []
    @computed = {}
    @sheets = tabs.each_with_index.map do |(name, values), index|
      sheet = { sheet_id: index.zero? ? 0 : 100 + index, title: name, index: index, rows: rows, columns: columns,
                frozen_rows: 0, frozen_columns: 0, cells: {} }
      values.each_with_index { |row, r| row.each_with_index { |v, c| sheet[:cells][[r, c]] = v unless v.nil? } }
      sheet
    end
  end

  # Simulates a human edit landing just before our next write.
  def concurrent_edit_before_write!(&block)
    @before_write = block
  end

  def fail_next_write!(error)
    @write_error = error
  end

  def bump!
    @version += 1
  end

  def sheet(title)
    @sheets.find { |s| s[:title] == title } or raise "no sheet #{title}"
  end

  def titles
    @sheets.sort_by { |s| s[:index] }.map { |s| s[:title] }
  end

  def cell(title, a1)
    range = SheetRanges.parse(a1)
    sheet(title)[:cells][[range[:start_row], range[:start_col]]]
  end

  def set_cell(title, a1, value)
    range = SheetRanges.parse(a1)
    sheet(title)[:cells][[range[:start_row], range[:start_col]]] = value
    bump!
  end

  def grid(title)
    s = sheet(title)
    max_r = s[:cells].keys.map(&:first).max
    return [] unless max_r

    (0..max_r).map do |r|
      row = (0...s[:columns]).map { |c| s[:cells][[r, c]] }
      row.pop while !row.empty? && row.last.nil?
      row
    end
  end

  def requests_of(kind)
    @batch_requests.select { |r| r.key?(kind) }.map { |r| r[kind] }
  end

  # ── Sheets API surface ─────────────────────────────────────────────

  def get_spreadsheet(_id, **)
    Google::Apis::SheetsV4::Spreadsheet.from_json({
      "properties" => { "title" => @title, "locale" => @locale, "timeZone" => @time_zone },
      "sheets" => @sheets.map do |s|
        { "properties" => {
          "sheetId" => s[:sheet_id], "title" => s[:title], "index" => s[:index], "sheetType" => "GRID",
          "gridProperties" => { "rowCount" => s[:rows], "columnCount" => s[:columns],
                                "frozenRowCount" => s[:frozen_rows], "frozenColumnCount" => s[:frozen_columns] }
        } }
      end
    }.to_json)
  end

  def batch_get_spreadsheet_values(_id, ranges:, value_render_option:, **)
    OpenStruct.new(value_ranges: ranges.map do |a1|
      s, range = locate(a1)
      end_row = range[:end_row] || s[:rows]
      end_col = range[:end_col] || s[:columns]
      rows = (range[:start_row]...end_row).map do |r|
        row = (range[:start_col]...end_col).map { |c| render(s[:cells][[r, c]], value_render_option) }
        row.pop while !row.empty? && row.last.nil?
        row
      end
      rows.pop while rows.any? && rows.last.empty?
      OpenStruct.new(range: a1, values: rows.empty? ? nil : rows)
    end)
  end

  def batch_update_values(_id, request)
    before_write!
    data = JSON.parse(request.to_json)
    raise "expected USER_ENTERED" unless data["valueInputOption"] == "USER_ENTERED"

    data["data"].each do |entry|
      s, range = locate(entry["range"])
      entry["values"].each_with_index do |row, r|
        row.each_with_index do |value, c|
          key = [range[:start_row] + r, range[:start_col] + c]
          raise client_error("exceeds grid limits") if key[0] >= s[:rows] || key[1] >= s[:columns]

          parsed = user_entered(value)
          parsed.nil? ? s[:cells].delete(key) : s[:cells][key] = parsed
        end
      end
      @value_writes << entry
    end
    bump!
    OpenStruct.new
  end

  def batch_update_spreadsheet(_id, request)
    before_write!
    requests = JSON.parse(request.to_json)["requests"]
    snapshot = Marshal.dump([@sheets, @locale, @time_zone])
    begin
      requests.each { |r| apply(r) }
    rescue StandardError
      @sheets, @locale, @time_zone = Marshal.load(snapshot)
      raise
    end
    @batch_requests.concat(requests)
    bump!
    OpenStruct.new(replies: [])
  end

  private

  def before_write!
    if @before_write
      hook = @before_write
      @before_write = nil
      hook.call(self)
    end
    return unless @write_error

    error = @write_error
    @write_error = nil
    raise error
  end

  def locate(a1)
    range = SheetRanges.parse(a1)
    s = sheet(range[:sheet])
    if range[:start_row] >= s[:rows] || range[:start_col] >= s[:columns] ||
       (range[:end_row] && range[:end_row] > s[:rows]) || (range[:end_col] && range[:end_col] > s[:columns])
      raise client_error("Range (#{a1}) exceeds grid limits")
    end

    [s, range]
  end

  def client_error(message)
    Google::Apis::ClientError.new("badRequest: #{message}", status_code: 400)
  end

  def blank?(value)
    value.nil? || value == ""
  end

  def user_entered(value)
    return nil if value == ""
    return value unless value.is_a?(String)
    return value.include?(".") ? value.to_f : value.to_i if value.match?(/\A-?\d+(\.\d+)?\z/)

    value
  end

  def render(value, option)
    return nil if value.nil?
    return value if option == "FORMULA"

    case value
    when true, false then value.to_s.upcase
    when Float then value.to_s
    when Numeric then value.to_s
    else
      value.start_with?("=") ? @computed.fetch(value, "0") : value
    end
  end

  def sheet_by_id(id)
    @sheets.find { |s| s[:sheet_id] == id } or raise client_error("No grid with id: #{id}")
  end

  def apply(request)
    kind, body = request.first
    case kind
    when "updateSpreadsheetProperties"
      @locale = body["properties"]["locale"] if body["fields"].include?("locale")
      @time_zone = body["properties"]["timeZone"] if body["fields"].include?("timeZone")
    when "updateSheetProperties"
      s = sheet_by_id(body["properties"]["sheetId"])
      props = body["properties"]
      body["fields"].split(",").each do |field|
        case field
        when "title" then s[:title] = props["title"]
        when "index" then move(s, props["index"])
        when "gridProperties.frozenRowCount" then s[:frozen_rows] = props.dig("gridProperties", "frozenRowCount").to_i
        when "gridProperties.frozenColumnCount" then s[:frozen_columns] = props.dig("gridProperties", "frozenColumnCount").to_i
        when "tabColor" then s[:tab_color] = props["tabColor"]
        end
      end
    when "addSheet"
      props = body["properties"]
      raise client_error("duplicate title") if @sheets.any? { |s| s[:title].casecmp?(props["title"]) }

      s = { sheet_id: props["sheetId"] || rand(1_000..9_999), title: props["title"], index: @sheets.length,
            rows: props.dig("gridProperties", "rowCount") || 1000,
            columns: props.dig("gridProperties", "columnCount") || 26,
            frozen_rows: 0, frozen_columns: 0, cells: {} }
      @sheets << s
      move(s, props["index"]) if props["index"]
    when "deleteSheet"
      s = sheet_by_id(body["sheetId"])
      @sheets.delete(s)
      @sheets.sort_by { |x| x[:index] }.each_with_index { |x, i| x[:index] = i }
    when "duplicateSheet"
      source = sheet_by_id(body["sourceSheetId"])
      copy = Marshal.load(Marshal.dump(source))
      copy[:sheet_id] = body["newSheetId"]
      copy[:title] = body["newSheetName"]
      copy[:index] = @sheets.length
      @sheets << copy
      move(copy, body["insertSheetIndex"]) if body["insertSheetIndex"]
    when "appendDimension"
      s = sheet_by_id(body["sheetId"])
      body["dimension"] == "ROWS" ? s[:rows] += body["length"] : s[:columns] += body["length"]
    when "insertDimension"
      shift(body["range"], insert: true)
    when "deleteDimension"
      shift(body["range"], insert: false)
    when "sortRange"
      sort(body)
    when "repeatCell", "updateBorders", "mergeCells", "unmergeCells", "updateDimensionProperties",
         "autoResizeDimensions", "setDataValidation"
      sheet_by_id(body.dig("range", "sheetId") || body.dig("dimensions", "sheetId"))
    else
      raise "FakeSheetsModel does not support #{kind}"
    end
  end

  def move(sheet, index)
    ordered = @sheets.sort_by { |s| s[:index] } - [sheet]
    ordered.insert([index, ordered.length].min, sheet)
    ordered.each_with_index { |s, i| s[:index] = i }
  end

  def shift(range, insert:)
    s = sheet_by_id(range["sheetId"])
    rows = range["dimension"] == "ROWS"
    start = range["startIndex"]
    count = range["endIndex"] - start
    limit = rows ? s[:rows] : s[:columns]
    raise client_error("index out of range") if start > limit || (!insert && range["endIndex"] > limit)

    axis = rows ? 0 : 1
    s[:cells] = s[:cells].each_with_object({}) do |(key, value), cells|
      pos = key[axis]
      if insert
        pos += count if pos >= start
      else
        next if pos >= start && pos < start + count
        pos -= count if pos >= start + count
      end
      new_key = key.dup
      new_key[axis] = pos
      cells[new_key] = value
    end
    delta = insert ? count : -count
    rows ? s[:rows] += delta : s[:columns] += delta
  end

  def sort(body)
    range = body["range"]
    s = sheet_by_id(range["sheetId"])
    start_row = range["startRowIndex"] || 0
    end_row = range["endRowIndex"] || s[:rows]
    start_col = range["startColumnIndex"] || 0
    end_col = range["endColumnIndex"] || s[:columns]
    rows = (start_row...end_row).map { |r| (start_col...end_col).map { |c| s[:cells][[r, c]] } }
    filled, empty = rows.partition { |row| row.any? { |v| !v.nil? } }
    filled.sort! do |a, b|
      body["sortSpecs"].each do |spec|
        i = spec["dimensionIndex"] - start_col
        cmp = a[i].to_s <=> b[i].to_s
        cmp = a[i] <=> b[i] if a[i].is_a?(Numeric) && b[i].is_a?(Numeric)
        cmp = -cmp if spec["sortOrder"] == "DESCENDING"
        break cmp unless cmp.zero?
      end.then { |result| result.is_a?(Integer) ? result : 0 }
    end
    (filled + empty).each_with_index do |row, r|
      row.each_with_index do |v, c|
        key = [start_row + r, start_col + c]
        v.nil? ? s[:cells].delete(key) : s[:cells][key] = v
      end
    end
  end
end

# Drive stand-in for Sheets specs: serves files and reports the model's
# version as the Drive file version.
class FakeSheetsDrive
  def initialize(files, model)
    @files = files.to_h { |file| [file.id, file] }
    @model = model
  end

  def get_file(id, fields: nil, **)
    file = @files.fetch(id) { raise Google::Apis::ClientError.new("notFound", status_code: 404) }
    return OpenStruct.new(id: id, version: @model.version) if fields.to_s.include?("version")

    file
  end

  def create_file(file, **)
    created = OpenStruct.new(id: "created", name: file.name, mime_type: file.mime_type, parents: file.parents,
                             trashed: false, shortcut_details: nil)
    @files[created.id] = created
    created
  end
end
