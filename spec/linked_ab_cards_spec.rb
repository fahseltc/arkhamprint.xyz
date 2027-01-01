require "rails_helper"

# Two-sided cards that ArkhamDB stores as two linked entries ("08011a" and
# "08011b", no plain "08011"): a bare code from the card list must print the
# "a" front with the "b" side as its real back, not a missing image.
RSpec.describe "linked a/b cards" do
  let(:meta) do
    {
      "08010" => { "faction_code" => "mystic" },
      "08011a" => { "faction_code" => "neutral" },
      "08011b" => { "faction_code" => "neutral" },
      "03047a" => { "faction_code" => "mythos", "double_sided" => true, "backimagesrc" => "/bundles/cards/03047ab.png" }
    }
  end

  before { allow(ArkhamDbHelper).to receive(:bundled_card_meta).and_return(meta) }

  describe ".canonical_card_code" do
    it "maps a bare code that only exists as a/b to the a side" do
      expect(ArkhamDbHelper.canonical_card_code("08011")).to eq "08011a"
    end

    it "leaves ordinary, suffixed and unknown codes alone" do
      expect(ArkhamDbHelper.canonical_card_code("08010")).to eq "08010"
      expect(ArkhamDbHelper.canonical_card_code("08011a")).to eq "08011a"
      expect(ArkhamDbHelper.canonical_card_code("99999")).to eq "99999"
    end

    it "leaves codes alone when the snapshot is unavailable" do
      allow(ArkhamDbHelper).to receive(:bundled_card_meta).and_return({})
      expect(ArkhamDbHelper.canonical_card_code("08011")).to eq "08011"
    end
  end

  describe ".resolve_back_url" do
    it "uses the linked b card as the back of an a card" do
      expect(ArkhamDbHelper.resolve_back_url("08011a")).to eq ArkhamDbHelper.get_card_image_url("08011b")
    end

    it "still prefers a double-sided card's own back image" do
      expect(ArkhamDbHelper.resolve_back_url("03047a")).to include("03047ab")
    end

    it "uses the faction back when there is no linked b card" do
      expect(ArkhamDbHelper.resolve_back_url("08010")).to eq CardBackHelper.path_for("mystic")
    end
  end

  describe GeneratePdfFromCardListJob do
    it "prints the a side for a bare a/b code and leaves other codes as given" do
      job = described_class.new
      job.instance_variable_set(:@card_ids, %w[08010 08011])
      urls = job.get_cards_hash.keys
      expect(urls).to eq [ ArkhamDbHelper.get_card_image_url("08010"), ArkhamDbHelper.get_card_image_url("08011a") ]
    end
  end
end
