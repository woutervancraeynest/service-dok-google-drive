module Tools
  class CreateSpreadsheet
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.create_spreadsheet(
          name: params["name"],
          parent_id: params["parent_id"],
          sheet_titles: params["sheet_titles"],
          locale: params["locale"],
          time_zone: params["time_zone"]
        )
      end
    end
  end

  class ReadSpreadsheet
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.read_spreadsheet(
          file_id: params["file_id"],
          range: params["range"],
          sheet: params["sheet"],
          include_formulas: params.fetch("include_formulas", false) == true
        )
      end
    end
  end

  class UpdateCells
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.update_cells(
          file_id: params["file_id"],
          range: params["range"],
          sheet: params["sheet"],
          values: params["values"],
          required_revision_id: params["required_revision_id"],
          replace_existing: params.fetch("replace_existing", false) == true,
          dry_run: params.fetch("dry_run", false) == true
        )
      end
    end
  end

  class AppendRows
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.append_rows(
          file_id: params["file_id"],
          sheet: params["sheet"],
          rows: params["rows"],
          start_column: params["start_column"],
          required_revision_id: params["required_revision_id"],
          dedup: params["dedup"],
          dry_run: params.fetch("dry_run", false) == true
        )
      end
    end
  end

  class FormatRange
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.format_ranges(
          file_id: params["file_id"],
          formats: params["formats"],
          required_revision_id: params["required_revision_id"]
        )
      end
    end
  end

  class ModifySheetStructure
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.modify_sheet_structure(
          file_id: params["file_id"],
          operations: params["operations"],
          required_revision_id: params["required_revision_id"],
          dry_run: params.fetch("dry_run", false) == true
        )
      end
    end
  end

  class ManageSheetTabs
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.manage_sheet_tabs(
          file_id: params["file_id"],
          operations: params["operations"],
          required_revision_id: params["required_revision_id"]
        )
      end
    end
  end

  class SetDataValidation
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.set_data_validation(
          file_id: params["file_id"],
          range: params["range"],
          sheet: params["sheet"],
          rule_type: params["rule_type"],
          values: params["values"],
          strict: params.fetch("strict", true) != false,
          show_dropdown: params.fetch("show_dropdown", true) != false,
          input_message: params["input_message"],
          required_revision_id: params["required_revision_id"]
        )
      end
    end
  end

  class SortRange
    extend GoogleAuth

    def self.call(params:, context:)
      with_google_client(context) do |client|
        client.sort_range(
          file_id: params["file_id"],
          range: params["range"],
          sheet: params["sheet"],
          sort_by: params["sort_by"],
          has_header: params.fetch("has_header", false) == true,
          required_revision_id: params["required_revision_id"]
        )
      end
    end
  end
end
