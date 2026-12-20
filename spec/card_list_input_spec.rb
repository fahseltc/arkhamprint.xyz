require "rails_helper"

# The card list tab accepts ArkhamDB card codes or card-page links, and rejects
# anything else (collector numbers, set/cycle links) before any downloads.
RSpec.describe GeneratePdfFromCardListJob do
  def parse(card_ids)
    job = described_class.new
    job.instance_variable_set(:@pdf_params, { "card_ids" => card_ids })
    job.parse_params
    job.instance_variable_get(:@card_ids)
  end

  it "accepts 5-digit codes with optional letter suffixes" do
    expect(parse(%w[01024 03322a 03322AB])).to eq(%w[01024 03322a 03322ab])
  end

  it "pulls the code out of ArkhamDB card links, any language subdomain" do
    expect(parse([ "https://arkhamdb.com/card/01024", "https://es.arkhamdb.com/card/06111" ])).to eq(%w[01024 06111])
  end

  it "rejects collector numbers and set/cycle links, listing them" do
    expect { parse([ "01024", "184", "https://arkhamdb.com/cycle/ptc", "605507" ]) }
      .to raise_error(ArgumentError, %r{These aren't ArkhamDB card IDs: 184, https://arkhamdb.com/cycle/ptc, 605507\. Use 5-digit})
  end

  it "shortens long lists and long entries in the message" do
    junk = (1..12).map(&:to_s) + [ "x" * 100 ]
    expect { parse(junk) }.to raise_error(ArgumentError) { |e|
      expect(e.message).to include("(and 5 more)")
      expect(e.message).not_to include("x" * 41)
    }
  end

  it "rejects HTML/script input like any other invalid entry" do
    expect { parse([ "<img src=x onerror=alert(1)>" ]) }.to raise_error(ArgumentError, /aren't ArkhamDB card IDs/)
  end

  it "still requires at least one entry" do
    expect { parse([]) }.to raise_error(ArgumentError, /card_ids must be present/)
  end
end
