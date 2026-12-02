require "spec_helper"

RSpec.describe SheetRanges do
  describe ".parse" do
    it "parses a single cell" do
      expect(described_class.parse("B2")).to eq(sheet: nil, start_row: 1, start_col: 1, end_row: 2, end_col: 2)
    end

    it "parses a range with a tab name" do
      expect(described_class.parse("Offerte!A1:C5"))
        .to eq(sheet: "Offerte", start_row: 0, start_col: 0, end_row: 5, end_col: 3)
    end

    it "parses quoted tab names with spaces, quotes and exclamation marks" do
      expect(described_class.parse("'Klant''s lijst!'!B2")[:sheet]).to eq("Klant's lijst!")
    end

    it "parses full columns, full rows and open-ended ranges" do
      expect(described_class.parse("A:C")).to include(start_row: 0, end_row: nil, start_col: 0, end_col: 3)
      expect(described_class.parse("2:5")).to include(start_row: 1, end_row: 5, start_col: 0, end_col: nil)
      expect(described_class.parse("A2:C")).to include(start_row: 1, end_row: nil, start_col: 0, end_col: 3)
    end

    it "normalises reversed ranges" do
      expect(described_class.parse("C5:A1")).to include(start_row: 0, end_row: 5, start_col: 0, end_col: 3)
    end

    it "rejects invalid references" do
      %w[Blad1 A0 A1:B2:C3 1A Tab! A:1 ABCD1].each do |bad|
        expect { described_class.parse(bad) }.to raise_error(SheetRanges::Error), bad
      end
    end
  end

  describe "column conversion" do
    it "round-trips column letters" do
      { "A" => 0, "Z" => 25, "AA" => 26, "AZ" => 51, "ZZ" => 701, "AAA" => 702 }.each do |letters, index|
        expect(described_class.column_index(letters)).to eq(index)
        expect(described_class.column_letter(index)).to eq(letters)
      end
    end
  end

  describe ".to_a1" do
    it "quotes tab names and builds ranges" do
      expect(described_class.to_a1("Klant's", 1, 1, 3, 4)).to eq("'Klant''s'!B2:D3")
      expect(described_class.to_a1("T", 0, 0, 1, 1)).to eq("'T'!A1")
      expect(described_class.to_a1("T", 0, 0, nil, 5)).to eq("'T'!A:E")
      expect(described_class.to_a1("T", 4, 0, nil, 5)).to eq("'T'!A5:E")
    end
  end

  describe ".validate_values!" do
    it "returns the grid size and written cell count" do
      expect(described_class.validate_values!([["a", 1, nil], [true]], max_cells: 10)).to eq([2, 3, 3])
    end

    it "rejects unsupported cells, oversize grids and all-null grids" do
      expect { described_class.validate_values!([[{}]], max_cells: 10) }.to raise_error(SheetRanges::Error, /string, number/)
      expect { described_class.validate_values!([[1] * 6] * 2, max_cells: 10) }.to raise_error(SheetRanges::Error, /maximum/)
      expect { described_class.validate_values!([[nil]], max_cells: 10) }.to raise_error(SheetRanges::Error, /only null/)
      expect { described_class.validate_values!("x", max_cells: 10) }.to raise_error(SheetRanges::Error)
    end
  end

  describe ".blocked_function" do
    it "detects external-data functions in formulas only" do
      expect(described_class.blocked_function('=SUM(A1)+IMPORTRANGE("x";"A1")')).to eq("IMPORTRANGE")
      expect(described_class.blocked_function("=image (\"https://x\")")).to eq("IMAGE")
      expect(described_class.blocked_function('=CONCAT("IMPORTDATA(";A1)')).to be_nil
      expect(described_class.blocked_function("=MYIMAGE(A1)")).to be_nil
      expect(described_class.blocked_function("Zie IMAGE(1) in de bijlage")).to be_nil
    end
  end

  describe ".value_segments" do
    it "splits rows on null cells" do
      expect(described_class.value_segments([[1, nil, 2, 3], [nil, "x"]], 4, 1)).to eq([
        { row: 4, col: 1, values: [1] },
        { row: 4, col: 3, values: [2, 3] },
        { row: 5, col: 2, values: ["x"] }
      ])
    end
  end

  describe ".compare" do
    it "classifies written and read-back values" do
      expect(described_class.compare(12.5, 12.5)).to eq(:match)
      expect(described_class.compare("Werk", "Werk")).to eq(:match)
      expect(described_class.compare("=sum(A1:A2)", "=SUM(A1:A2)")).to eq(:match)
      expect(described_class.compare("=A1+A2", "=A2+A1")).to eq(:converted)
      expect(described_class.compare("12,5", 12.5)).to eq(:converted)
      expect(described_class.compare("'0475", "0475")).to eq(:match)
      expect(described_class.compare("", nil)).to eq(:match)
      expect(described_class.compare("Werk", nil)).to eq(:mismatch)
      expect(described_class.compare("Werk", "Ander")).to eq(:mismatch)
      expect(described_class.compare(true, false)).to eq(:mismatch)
    end
  end

  describe ".color" do
    it "converts hex colours to fractions" do
      expect(described_class.color("#FF8000")).to eq("red" => 1.0, "green" => 0.502, "blue" => 0.0)
      expect(described_class.color("fff")).to eq("red" => 1.0, "green" => 1.0, "blue" => 1.0)
      expect { described_class.color("red") }.to raise_error(SheetRanges::Error, /hex/)
    end
  end

  describe ".format_requests" do
    let(:grid) { { "sheetId" => 7, "startRowIndex" => 0, "endRowIndex" => 1 } }

    it "builds a repeatCell request with a field mask for only the given options" do
      requests = described_class.format_requests(grid, {
        "bold" => true, "background_color" => "#1F4E79", "font_color" => "#FFFFFF", "number_format" => "currency_eur"
      })

      expect(requests.length).to eq(1)
      repeat = requests.first["repeatCell"]
      expect(repeat["range"]).to eq(grid)
      expect(repeat["cell"]["userEnteredFormat"]).to include(
        "textFormat" => { "bold" => true, "foregroundColor" => described_class.color("#FFFFFF") },
        "numberFormat" => { "type" => "CURRENCY", "pattern" => "\"€ \"#,##0.00" }
      )
      expect(repeat["fields"].split(",")).to contain_exactly(
        "userEnteredFormat.textFormat.bold", "userEnteredFormat.textFormat.foregroundColor",
        "userEnteredFormat.backgroundColor", "userEnteredFormat.numberFormat"
      )
    end

    it "adds borders and clear requests" do
      requests = described_class.format_requests(grid, {
        "clear" => true, "borders" => { "style" => "solid_medium", "color" => "#000", "sides" => %w[bottom] }
      })

      expect(requests.map(&:keys).flatten).to eq(%w[repeatCell updateBorders])
      expect(requests.last["updateBorders"].keys).to contain_exactly("range", "bottom")
    end

    it "rejects unknown or empty options" do
      expect { described_class.format_requests(grid, { "blink" => true }) }.to raise_error(SheetRanges::Error, /Unknown/)
      expect { described_class.format_requests(grid, { "range" => "A1" }) }.to raise_error(SheetRanges::Error, /at least one/)
      expect { described_class.format_requests(grid, { "font_size" => 200 }) }.to raise_error(SheetRanges::Error, /font_size/)
      expect { described_class.format_requests(grid, { "number_format" => "euro" }) }.to raise_error(SheetRanges::Error, /currency_eur/)
    end
  end

  describe ".validation_rule" do
    it "builds dropdown, numeric and clear rules" do
      expect(described_class.validation_rule("list", values: %w[Open Betaald])).to include(
        "condition" => { "type" => "ONE_OF_LIST", "values" => [{ "userEnteredValue" => "Open" }, { "userEnteredValue" => "Betaald" }] },
        "strict" => true, "showCustomUi" => true
      )
      expect(described_class.validation_rule("number_between", values: [0, "100"])["condition"])
        .to eq("type" => "NUMBER_BETWEEN", "values" => [{ "userEnteredValue" => "0" }, { "userEnteredValue" => "100" }])
      expect(described_class.validation_rule("clear")).to be_nil
      expect { described_class.validation_rule("number_between", values: [1]) }.to raise_error(SheetRanges::Error)
    end
  end
end
