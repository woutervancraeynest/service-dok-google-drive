# Pure helpers for Google Sheets operations: A1 parsing, grid ranges,
# colours, number formats, request builders and post-write comparison.
# No network calls. Request builders return Sheets API JSON-shaped hashes
# (camelCase keys); the client converts them to API objects.
module SheetRanges
  class Error < ArgumentError; end

  MAX_COLUMNS = 18_278 # ZZZ
  MAX_ROWS = 10_000_000
  MAX_TEXT_LENGTH = 50_000
  REF_PART = /\A([A-Za-z]{1,3})?([1-9]\d*)?\z/.freeze
  HEX_COLOR = /\A#?(\h{3}|\h{6})\z/.freeze
  # Functions that read other spreadsheets or fetch URLs would bypass the
  # project folder boundary or leak data to external hosts.
  BLOCKED_FUNCTIONS = %w[IMPORTRANGE IMPORTDATA IMPORTXML IMPORTHTML IMPORTFEED IMAGE].freeze
  BLOCKED_FUNCTION_PATTERN = /(?<![A-Z0-9_.])(#{BLOCKED_FUNCTIONS.join('|')})\s*\(/i.freeze
  FORMULA_ERROR = /\A#(REF!|NAME\?|VALUE!|DIV\/0!|N\/A|NUM!|NULL!|ERROR!|SPILL!|CALC!)/.freeze

  NUMBER_FORMATS = {
    "currency_eur" => { "type" => "CURRENCY", "pattern" => "\"€ \"#,##0.00" },
    "number_2" => { "type" => "NUMBER", "pattern" => "#,##0.00" },
    "integer" => { "type" => "NUMBER", "pattern" => "#,##0" },
    "percent" => { "type" => "PERCENT", "pattern" => "0%" },
    "percent_2" => { "type" => "PERCENT", "pattern" => "0.00%" },
    "date" => { "type" => "DATE", "pattern" => "dd/mm/yyyy" },
    "date_time" => { "type" => "DATE_TIME", "pattern" => "dd/mm/yyyy hh:mm" },
    "text" => { "type" => "TEXT", "pattern" => "@" }
  }.freeze
  NUMBER_FORMAT_TYPES = %w[TEXT NUMBER PERCENT CURRENCY DATE TIME DATE_TIME SCIENTIFIC].freeze

  HORIZONTAL_ALIGNMENTS = { "left" => "LEFT", "center" => "CENTER", "right" => "RIGHT" }.freeze
  VERTICAL_ALIGNMENTS = { "top" => "TOP", "middle" => "MIDDLE", "bottom" => "BOTTOM" }.freeze
  WRAP_STRATEGIES = { "overflow" => "OVERFLOW_CELL", "clip" => "CLIP", "wrap" => "WRAP" }.freeze
  BORDER_STYLES = {
    "solid" => "SOLID", "solid_medium" => "SOLID_MEDIUM", "solid_thick" => "SOLID_THICK",
    "dashed" => "DASHED", "dotted" => "DOTTED", "double" => "DOUBLE", "none" => "NONE"
  }.freeze
  BORDER_SIDES = {
    "top" => "top", "bottom" => "bottom", "left" => "left", "right" => "right",
    "inner_horizontal" => "innerHorizontal", "inner_vertical" => "innerVertical"
  }.freeze
  BORDER_SIDE_GROUPS = {
    "all" => BORDER_SIDES.keys,
    "outer" => %w[top bottom left right],
    "inner" => %w[inner_horizontal inner_vertical]
  }.freeze
  VALIDATION_NUMBER_CONDITIONS = {
    "number_between" => ["NUMBER_BETWEEN", 2],
    "number_greater_than" => ["NUMBER_GREATER", 1],
    "number_greater_than_or_equal" => ["NUMBER_GREATER_THAN_EQ", 1],
    "number_less_than" => ["NUMBER_LESS", 1],
    "number_less_than_or_equal" => ["NUMBER_LESS_THAN_EQ", 1]
  }.freeze
  MERGE_TYPES = { "all" => "MERGE_ALL", "rows" => "MERGE_ROWS", "columns" => "MERGE_COLUMNS" }.freeze
  FORMAT_KEYS = %w[
    bold italic underline strikethrough font_size font_family font_color background_color
    horizontal_alignment vertical_alignment wrap number_format borders clear
  ].freeze

  class << self
    # ── A1 notation ───────────────────────────────────────────────────

    # Parses "A1", "B2:D10", "A:C", "2:5", "A2:C" with an optional
    # "Tab!" or "'Tab name'!" prefix. Returns 0-based indices with
    # exclusive ends; nil ends are unbounded.
    def parse(a1)
      sheet, ref = split_sheet(a1.to_s.strip)
      raise Error, "Range '#{a1}' has no cell reference after the tab name." if ref.to_s.empty?

      parts = ref.split(":", -1)
      raise Error, "Range '#{a1}' is not valid A1 notation." if parts.length > 2 || parts.any?(&:empty?)

      first = parse_part(parts[0], a1)
      if parts.length == 1
        raise Error, "Range '#{a1}' must be a cell such as B2." unless first[:col] && first[:row]

        return build(sheet, first[:row], first[:col], first[:row] + 1, first[:col] + 1)
      end

      second = parse_part(parts[1], a1)
      if first[:col] && first[:row]
        raise Error, "Range '#{a1}' is not valid A1 notation." unless second[:col]

        start_row, end_row = first[:row], second[:row]&.+(1)
        start_col, end_col = first[:col], second[:col] + 1
      elsif first[:col] && second[:col] && !first[:row] && !second[:row]
        start_row, end_row = 0, nil
        start_col, end_col = first[:col], second[:col] + 1
      elsif first[:row] && second[:row] && !first[:col] && !second[:col]
        start_row, end_row = first[:row], second[:row] + 1
        start_col, end_col = 0, nil
      else
        raise Error, "Range '#{a1}' is not valid A1 notation."
      end

      start_row, end_row = end_row - 1, start_row + 1 if end_row && end_row <= start_row
      start_col, end_col = end_col - 1, start_col + 1 if end_col && end_col <= start_col
      build(sheet, start_row, start_col, end_row, end_col)
    end

    def column_index(letters)
      value = letters.to_s.strip.upcase
      raise Error, "'#{letters}' is not a column letter such as A or AB." unless value.match?(/\A[A-Z]{1,3}\z/)

      value.each_char.reduce(0) { |sum, char| sum * 26 + (char.ord - 64) } - 1
    end

    def column_letter(index)
      raise Error, "Column index out of range." if index.negative? || index >= MAX_COLUMNS

      letters = +""
      n = index + 1
      while n.positive?
        n, rem = (n - 1).divmod(26)
        letters.prepend((65 + rem).chr)
      end
      letters
    end

    def quote_sheet(title)
      "'#{title.to_s.gsub("'", "''")}'"
    end

    def cell_a1(row, col)
      "#{column_letter(col)}#{row + 1}"
    end

    # Builds an A1 string; nil end_row means open-ended rows.
    def to_a1(title, start_row, start_col, end_row, end_col)
      ref = if end_row.nil? && start_row.zero?
        "#{column_letter(start_col)}:#{column_letter(end_col - 1)}"
      elsif end_row.nil?
        "#{cell_a1(start_row, start_col)}:#{column_letter(end_col - 1)}"
      elsif end_row - start_row == 1 && end_col - start_col == 1
        cell_a1(start_row, start_col)
      else
        "#{cell_a1(start_row, start_col)}:#{cell_a1(end_row - 1, end_col - 1)}"
      end
      title ? "#{quote_sheet(title)}!#{ref}" : ref
    end

    def range_a1(title, range)
      if range[:end_col].nil?
        return quote_sheet(title) if range[:end_row].nil?

        return "#{quote_sheet(title)}!#{range[:start_row] + 1}:#{range[:end_row]}"
      end
      to_a1(title, range[:start_row], range[:start_col], range[:end_row], range[:end_col])
    end

    def grid_range(sheet_id, range)
      {
        "sheetId" => sheet_id,
        "startRowIndex" => range[:start_row],
        "endRowIndex" => range[:end_row],
        "startColumnIndex" => range[:start_col],
        "endColumnIndex" => range[:end_col]
      }.compact
    end

    # ── Values ────────────────────────────────────────────────────────

    # Validates a 2D grid of cell values (String, Numeric, true/false or
    # nil). Returns [row_count, column_count, non_nil_count].
    def validate_values!(values, max_cells:, label: "values")
      unless values.is_a?(Array) && values.any? && values.all? { |row| row.is_a?(Array) }
        raise Error, "#{label} must be a non-empty array of rows, each row an array of cells."
      end

      cols = values.map(&:length).max
      raise Error, "#{label} contains no cells." if cols.zero?
      raise Error, "#{label} has #{values.length * cols} cells; the maximum is #{max_cells}." if values.length * cols > max_cells

      written = 0
      values.each_with_index do |row, r|
        row.each_with_index do |cell, c|
          next if cell.nil?

          unless cell.is_a?(String) || cell.is_a?(Numeric) || cell == true || cell == false
            raise Error, "#{label}[#{r}][#{c}] must be a string, number, boolean or null."
          end
          if cell.is_a?(Float) && !cell.finite?
            raise Error, "#{label}[#{r}][#{c}] must be a finite number."
          end
          if cell.is_a?(String) && cell.length > MAX_TEXT_LENGTH
            raise Error, "#{label}[#{r}][#{c}] exceeds #{MAX_TEXT_LENGTH} characters."
          end
          if (function = blocked_function(cell))
            raise Error, "#{label}[#{r}][#{c}] uses #{function}, which reads data outside this spreadsheet " \
                         "or from the internet and is not allowed."
          end
          written += 1
        end
      end
      raise Error, "#{label} contains only null cells; nothing to write." if written.zero?

      [values.length, cols, written]
    end

    # Splits rows into contiguous runs of non-nil cells so null cells are
    # left untouched. Returns [{ row:, col:, values: [...] }] (0-based).
    def value_segments(values, start_row, start_col)
      segments = []
      values.each_with_index do |row, r|
        run = nil
        row.each_with_index do |cell, c|
          if cell.nil?
            run = nil
            next
          end
          if run.nil?
            run = { row: start_row + r, col: start_col + c, values: [] }
            segments << run
          end
          run[:values] << cell
        end
      end
      segments
    end

    def blank?(value)
      value.nil? || (value.is_a?(String) && value.strip.empty?)
    end

    # Compares a written value with the value read back with the FORMULA
    # render option. Returns :match, :converted (Sheets parsed the input,
    # e.g. text into a number or date) or :mismatch.
    def compare(written, actual)
      return blank?(actual) ? :match : :mismatch if written == ""
      return :mismatch if blank?(actual)

      case written
      when true, false
        actual == written ? :match : :mismatch
      when Numeric
        if actual.is_a?(Numeric)
          (actual - written).abs <= 1e-9 * [1, written.abs].max ? :match : :mismatch
        else
          :converted
        end
      else
        text = written.to_s
        if formula?(text)
          return :mismatch unless actual.is_a?(String) && formula?(actual)

          normalize_formula(actual) == normalize_formula(text) ? :match : :converted
        elsif actual.is_a?(String)
          return :match if actual == text || actual.strip == text.strip
          return :match if text.start_with?("'") && actual == text[1..]

          :mismatch
        else
          :converted
        end
      end
    end

    # Returns the name of a blocked function used in a formula-like string
    # (leading =, + or -), ignoring text inside string literals.
    def blocked_function(value)
      return nil unless value.is_a?(String) && value.lstrip.match?(/\A[=+\-]/)

      value.gsub(/"(?:[^"]|"")*"/, '""')[BLOCKED_FUNCTION_PATTERN, 1]&.upcase
    end

    def formula?(value)
      value.is_a?(String) && value.start_with?("=") && value.length > 1
    end

    def normalize_formula(formula)
      formula.to_s.gsub(/\s+/, "").upcase
    end

    def formula_error?(formatted)
      formatted.is_a?(String) && formatted.match?(FORMULA_ERROR)
    end

    # ── Colours and formats ───────────────────────────────────────────

    def color(hex)
      match = hex.to_s.strip.match(HEX_COLOR)
      raise Error, "Colour '#{hex}' must be a hex value such as #1F4E79." unless match

      digits = match[1]
      digits = digits.chars.map { |d| d * 2 }.join if digits.length == 3
      r, g, b = digits.scan(/../).map { |pair| (pair.to_i(16) / 255.0).round(4) }
      { "red" => r, "green" => g, "blue" => b }
    end

    def number_format(spec)
      case spec
      when String
        preset = NUMBER_FORMATS[spec.strip.downcase]
        return preset.dup if preset

        raise Error, "Unknown number_format '#{spec}'. Use one of #{NUMBER_FORMATS.keys.join(', ')} " \
                     "or { \"type\": ..., \"pattern\": ... }."
      when Hash
        type = spec["type"].to_s.strip.upcase
        pattern = spec["pattern"].to_s
        raise Error, "number_format.type must be one of #{NUMBER_FORMAT_TYPES.join(', ')}." unless NUMBER_FORMAT_TYPES.include?(type)
        raise Error, "number_format.pattern is required." if pattern.strip.empty?
        raise Error, "number_format.pattern is too long." if pattern.length > 200

        { "type" => type, "pattern" => pattern }
      else
        raise Error, "number_format must be a preset name or an object with type and pattern."
      end
    end

    # Builds the requests for one format spec on one grid range.
    def format_requests(grid, spec)
      unknown = spec.keys - FORMAT_KEYS - %w[range sheet]
      raise Error, "Unknown format option(s): #{unknown.join(', ')}." if unknown.any?
      if (spec.keys & FORMAT_KEYS).empty?
        raise Error, "Provide at least one format option (#{FORMAT_KEYS.join(', ')})."
      end

      requests = []
      if spec["clear"] == true
        requests << { "repeatCell" => { "range" => grid, "cell" => {}, "fields" => "userEnteredFormat" } }
      end

      format = {}
      fields = []
      text_format = {}
      %w[bold italic underline strikethrough].each do |key|
        next unless spec.key?(key)
        raise Error, "#{key} must be true or false." unless [true, false].include?(spec[key])

        text_format[key] = spec[key]
        fields << "userEnteredFormat.textFormat.#{key}"
      end
      if spec.key?("font_size")
        size = spec["font_size"]
        raise Error, "font_size must be an integer from 6 to 72." unless size.is_a?(Integer) && size.between?(6, 72)

        text_format["fontSize"] = size
        fields << "userEnteredFormat.textFormat.fontSize"
      end
      if spec.key?("font_family")
        family = spec["font_family"].to_s.strip
        raise Error, "font_family must be a font name such as Arial." if family.empty? || family.length > 100

        text_format["fontFamily"] = family
        fields << "userEnteredFormat.textFormat.fontFamily"
      end
      if spec.key?("font_color")
        text_format["foregroundColor"] = color(spec["font_color"])
        fields << "userEnteredFormat.textFormat.foregroundColor"
      end
      format["textFormat"] = text_format if text_format.any?

      if spec.key?("background_color")
        format["backgroundColor"] = color(spec["background_color"])
        fields << "userEnteredFormat.backgroundColor"
      end
      if spec.key?("horizontal_alignment")
        format["horizontalAlignment"] = lookup(HORIZONTAL_ALIGNMENTS, spec["horizontal_alignment"], "horizontal_alignment")
        fields << "userEnteredFormat.horizontalAlignment"
      end
      if spec.key?("vertical_alignment")
        format["verticalAlignment"] = lookup(VERTICAL_ALIGNMENTS, spec["vertical_alignment"], "vertical_alignment")
        fields << "userEnteredFormat.verticalAlignment"
      end
      if spec.key?("wrap")
        format["wrapStrategy"] = lookup(WRAP_STRATEGIES, spec["wrap"], "wrap")
        fields << "userEnteredFormat.wrapStrategy"
      end
      if spec.key?("number_format")
        format["numberFormat"] = number_format(spec["number_format"])
        fields << "userEnteredFormat.numberFormat"
      end

      if fields.any?
        requests << {
          "repeatCell" => {
            "range" => grid,
            "cell" => { "userEnteredFormat" => format },
            "fields" => fields.join(",")
          }
        }
      end
      requests << borders_request(grid, spec["borders"]) if spec.key?("borders")
      requests
    end

    def borders_request(grid, borders)
      raise Error, "borders must be an object with style, color and sides." unless borders.is_a?(Hash)

      style = lookup(BORDER_STYLES, borders.fetch("style", "solid"), "borders.style")
      border = { "style" => style }
      border["color"] = color(borders["color"]) if borders["color"] && style != "NONE"

      sides = borders.fetch("sides", "outer")
      sides = BORDER_SIDE_GROUPS[sides] if sides.is_a?(String)
      unless sides.is_a?(Array) && sides.any?
        raise Error, "borders.sides must be all, outer, inner or a list of sides."
      end

      request = { "range" => grid }
      sides.each do |side|
        key = BORDER_SIDES[side.to_s]
        raise Error, "Unknown border side '#{side}'. Use #{BORDER_SIDES.keys.join(', ')}." unless key

        request[key] = border
      end
      { "updateBorders" => request }
    end

    # Returns a DataValidationRule hash, or nil for rule_type "clear".
    def validation_rule(rule_type, values: nil, strict: true, show_dropdown: true, input_message: nil, source_a1: nil)
      type = rule_type.to_s.strip
      return nil if type == "clear"

      values = Array(values)
      condition = case type
      when "list"
        items = values.map { |v| v.to_s.strip }.reject(&:empty?)
        raise Error, "list needs 1 to 500 values." unless items.length.between?(1, 500)

        { "type" => "ONE_OF_LIST", "values" => items.map { |v| { "userEnteredValue" => v } } }
      when "list_from_range"
        raise Error, "list_from_range needs a source range." if source_a1.to_s.empty?

        { "type" => "ONE_OF_RANGE", "values" => [{ "userEnteredValue" => "=#{source_a1}" }] }
      when "checkbox"
        { "type" => "BOOLEAN" }
      when "date"
        { "type" => "DATE_IS_VALID" }
      else
        api_type, arity = VALIDATION_NUMBER_CONDITIONS.fetch(type) do
          raise Error, "Unknown rule_type '#{type}'. Use list, list_from_range, checkbox, date, " \
                       "#{VALIDATION_NUMBER_CONDITIONS.keys.join(', ')} or clear."
        end
        numbers = values.map { |v| numeric(v) }
        raise Error, "#{type} needs #{arity} numeric value(s)." unless numbers.length == arity && numbers.all?

        { "type" => api_type, "values" => numbers.map { |n| { "userEnteredValue" => n.to_s } } }
      end

      rule = { "condition" => condition, "strict" => strict != false }
      rule["showCustomUi"] = show_dropdown != false if type.start_with?("list")
      message = input_message.to_s.strip
      raise Error, "input_message may not exceed 500 characters." if message.length > 500

      rule["inputMessage"] = message unless message.empty?
      rule
    end

    def merge_type(value)
      lookup(MERGE_TYPES, value || "all", "merge_type")
    end

    def lookup(table, value, label)
      table.fetch(value.to_s.strip.downcase) do
        raise Error, "#{label} must be one of #{table.keys.join(', ')}."
      end
    end

    private

    def numeric(value)
      return value if value.is_a?(Numeric) && value.to_f.finite?
      return nil unless value.is_a?(String) && value.strip.match?(/\A-?\d+(\.\d+)?\z/)

      value.include?(".") ? value.to_f : value.to_i
    end

    def build(sheet, start_row, start_col, end_row, end_col)
      raise Error, "Range exceeds the maximum number of columns." if end_col && end_col > MAX_COLUMNS
      raise Error, "Range exceeds the maximum number of rows." if end_row && end_row > MAX_ROWS

      { sheet: sheet, start_row: start_row, start_col: start_col, end_row: end_row, end_col: end_col }
    end

    def parse_part(part, a1)
      match = part.strip.match(REF_PART)
      raise Error, "Range '#{a1}' is not valid A1 notation." unless match && (match[1] || match[2])

      {
        col: match[1] && column_index(match[1]),
        row: match[2] && (match[2].to_i - 1)
      }
    end

    def split_sheet(value)
      if value.start_with?("'")
        i = 1
        title = +""
        while i < value.length
          char = value[i]
          if char == "'"
            if value[i + 1] == "'"
              title << "'"
              i += 2
              next
            end
            break
          end
          title << char
          i += 1
        end
        raise Error, "Range '#{value}' has an unterminated quoted tab name." if i >= value.length

        rest = value[(i + 1)..]
        raise Error, "Range '#{value}' must have '!' after the quoted tab name." unless rest.start_with?("!")

        [title, rest[1..]]
      elsif (index = value.rindex("!"))
        title = value[0...index]
        raise Error, "Range '#{value}' has an empty tab name." if title.empty?

        [title, value[(index + 1)..]]
      else
        [nil, value]
      end
    end
  end
end
