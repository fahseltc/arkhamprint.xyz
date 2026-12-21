require "rails_helper"
require "zlib"

# End-to-end specs for PdfHelper that run the REAL pipeline: ImageMagick
# (MiniMagick) crop, Prawn page rendering, and HexaPDF batched merge. Only the
# card images are synthetic (tiny solid-colour PNGs written to a temp dir), so
# nothing touches the network. These exist to catch breakage when Dependabot
# bumps prawn, hexapdf, mini_magick, or their dependencies.
RSpec.describe PdfHelper do
  # Writes a solid-colour PNG without needing ImageMagick, so a broken
  # ImageMagick install fails the PdfHelper examples rather than the fixture.
  def write_png(path, width: 250, height: 350, rgb: [ 200, 30, 30 ])
    chunk = lambda do |type, data|
      [ data.bytesize ].pack("N") + type + data + [ Zlib.crc32(type + data) ].pack("N")
    end
    row = "\x00".b + (rgb.pack("C*") * width)
    raw = row * height
    png = "\x89PNG\r\n\x1a\n".b +
          chunk.call("IHDR", [ width, height, 8, 2, 0, 0, 0 ].pack("NNCCCCC")) +
          chunk.call("IDAT", Zlib.deflate(raw)) +
          chunk.call("IEND", "")
    File.binwrite(path, png)
    path.to_s
  end

  def page_count(tempfile)
    HexaPDF::Document.open(tempfile.path).pages.count
  end

  # Leftover per-job temp files (page + merge intermediates) for a job id.
  def leftover_files(job_id)
    Dir.glob(PdfHelper::PDF_TMP_DIR.join("pdf_job_#{job_id}_*").to_s)
  end

  let(:dir) { Dir.mktmpdir("pdf_helper_spec") }
  let(:front_a) { write_png(File.join(dir, "front_a.png")) }
  let(:front_b) { write_png(File.join(dir, "front_b.png"), rgb: [ 30, 30, 200 ]) }
  let(:back)    { write_png(File.join(dir, "back.png"), rgb: [ 30, 200, 30 ]) }
  let(:job_id)  { "spec-#{SecureRandom.hex(4)}" }
  let(:result_files) { [] }

  after do
    result_files.each { |f| f.close! rescue nil }
    FileUtils.rm_rf(dir)
  end

  def generate(cards, **opts, &block)
    block ||= proc { }
    result_files << (file = PdfHelper.generate(cards, "LETTER", job_id: job_id, **opts, &block))
    file
  end

  def generate_with_backs(records, **opts, &block)
    block ||= proc { }
    result_files << (file = PdfHelper.generate_with_backs(records, "LETTER", job_id: job_id, **opts, &block))
    file
  end

  describe ".generate" do
    it "puts nine cards on a single LETTER page" do
      file = generate({ front_a => 9 })

      pdf = HexaPDF::Document.open(file.path)
      expect(pdf.pages.count).to eq(1)
      expect(pdf.pages.first.box(:media).value).to eq([ 0, 0, 612, 792 ])
    end

    it "starts a new page for the tenth card and spreads quantities across pages" do
      file = generate({ front_a => 6, front_b => 5 })

      expect(page_count(file)).to eq(2)
    end

    it "embeds the card images" do
      file = generate({ front_a => 2, front_b => 1 })

      images = HexaPDF::Document.open(file.path).pages.first.resources[:XObject]
      expect(images.value).not_to be_empty
    end

    it "yields a running card count for progress reporting" do
      seen = []
      generate({ front_a => 4, front_b => 7 }) { |n| seen << n }

      expect(seen).to eq((1..11).to_a)
    end

    it "renders with a card gap, cut marks, and bleed together" do
      file = generate({ front_a => 9 }, gap: PdfHelper::DEFAULT_GAP, cut_marks: true, bleed: PdfHelper::BLEED)

      expect(page_count(file)).to eq(1)
    end

    it "renders with cut marks disabled and no gap" do
      file = generate({ front_a => 9 }, gap: PdfHelper::NO_GAP, cut_marks: false)

      expect(page_count(file)).to eq(1)
    end

    it "skips a missing image but still renders the page and counts the card" do
      seen = []
      file = generate({ front_a => 1, File.join(dir, "does_not_exist.png") => 1 }) { |n| seen << n }

      expect(page_count(file)).to eq(1)
      expect(seen).to eq([ 1, 2 ])
    end

    it "downloads http sources through the image cache" do
      url = "https://arkhamdb.com/bundles/cards/spec-#{SecureRandom.hex(3)}.png"
      allow(CardImageCache).to receive(:fetch).with(url).and_return(front_a)

      file = generate({ url => 1 })

      expect(CardImageCache).to have_received(:fetch).with(url).at_least(:once)
      expect(page_count(file)).to eq(1)
    end

    it "deletes a cache-overflow image after opening it but keeps real cache files" do
      overflow_dir = Pathname.new(Dir.mktmpdir("overflow_pdf_spec"))
      stub_const("CardImageCache::OVERFLOW_DIR", overflow_dir)
      overflow_copy = write_png(overflow_dir.join("copy.png").to_s)
      url = "https://cdn.arkham.build/optimized/overflow.png"
      allow(CardImageCache).to receive(:fetch).with(url).and_return(overflow_copy)

      file = generate({ url => 1, front_a => 1 })

      expect(page_count(file)).to eq(1)
      expect(File.exist?(overflow_copy)).to be false
      expect(File.exist?(front_a)).to be true
    ensure
      FileUtils.rm_rf(overflow_dir)
    end

    it "removes its per-page temp files once the merged PDF is returned" do
      generate({ front_a => 20 })

      expect(leftover_files(job_id).size).to eq(1) # only the merged result remains
    end

    it "produces a PDF with the standard header that HexaPDF can reopen" do
      file = generate({ front_a => 9 })

      expect(File.binread(file.path, 5)).to eq("%PDF-")
      expect { HexaPDF::Document.open(file.path).pages.each(&:contents) }.not_to raise_error
    end
  end

  describe "batched merge" do
    # MERGE_BATCH_SIZE is 10 in production. Shrinking it forces the recursive
    # multi-level merge path (batch -> intermediates -> merge again) with only a
    # handful of pages, so the spec stays fast.
    it "merges recursively when pages outnumber the batch size" do
      stub_const("PdfHelper::MERGE_BATCH_SIZE", 2)

      file = generate({ front_a => 45 }) # 5 pages -> 3 intermediates -> 2 -> 1

      expect(page_count(file)).to eq(5)
    end

    it "carries a leftover single page forward unmerged" do
      stub_const("PdfHelper::MERGE_BATCH_SIZE", 2)

      file = generate({ front_a => 27 }) # 3 pages: one pair merged, one carried

      expect(page_count(file)).to eq(3)
    end

    it "raises when asked to combine zero pages" do
      expect { PdfHelper.send(:combine_pages, [], job_id) }.to raise_error("No pages to combine")
    end
  end

  describe ".generate_with_backs" do
    it "emits a back page after every front page" do
      records = [ { front_url: front_a, back_url: back, quantity: 9 } ]

      file = generate_with_backs(records)

      expect(page_count(file)).to eq(2)
    end

    it "pairs pages for a partial second chunk" do
      records = [ { front_url: front_a, back_url: back, quantity: 6 },
                  { front_url: front_b, back_url: back, quantity: 5 } ]

      file = generate_with_backs(records)

      expect(page_count(file)).to eq(4) # 2 fronts + 2 backs
    end

    it "yields progress counting both the front and back image of each card" do
      seen = []
      records = [ { front_url: front_a, back_url: back, quantity: 3 } ]

      generate_with_backs(records) { |n| seen << n }

      expect(seen.last).to eq(6)
      expect(seen).to eq(seen.sort)
    end

    %w[none long_edge short_edge].each do |mode|
      it "renders with duplex_mode=#{mode}" do
        records = [ { front_url: front_a, back_url: back, quantity: 4 } ]

        file = generate_with_backs(records, duplex_mode: mode)

        expect(page_count(file)).to eq(2)
      end
    end

    it "cleans up intermediate files" do
      generate_with_backs([ { front_url: front_a, back_url: back, quantity: 18 } ])

      expect(leftover_files(job_id).size).to eq(1)
    end
  end

  describe "layout helpers" do
    it "lays out nine slots row-major on the grid" do
      positions = described_class.grid_positions(0)

      expect(positions.size).to eq(9)
      expect(positions.map(&:first).uniq.sort).to eq([ 0, 180, 360 ])
      expect(positions.map(&:last).uniq.sort).to eq([ 252, 504, 756 ])
    end

    it "widens the pitch by the gap" do
      positions = described_class.grid_positions(10)

      expect(positions[1][0] - positions[0][0]).to eq(190)
    end

    it "keeps the whole grid inside the page for any gap" do
      [ 0, PdfHelper::DEFAULT_GAP, PdfHelper::PRINTSHOP_GAP ].each do |gap|
        left, top = described_class.margins_for(gap)
        grid_w = (3 * (PdfHelper::CARD_WIDTH + gap)) - gap
        grid_h = (3 * (PdfHelper::CARD_HEIGHT + gap)) - gap

        expect(left).to be >= 0
        expect(top).to be >= 0
        expect(left * 2 + grid_w).to be_within(0.001).of(PdfHelper::PAGE_WIDTH)
        expect(top * 2 + grid_h).to be_within(0.001).of(PdfHelper::PAGE_HEIGHT)
      end
    end

    describe ".back_slot_for" do
      it "keeps the slot when there is no mirroring" do
        expect((0..8).map { |s| described_class.back_slot_for(s, "none") }).to eq((0..8).to_a)
      end

      it "mirrors columns for long_edge" do
        expect((0..8).map { |s| described_class.back_slot_for(s, "long_edge") }).to eq([ 2, 1, 0, 5, 4, 3, 8, 7, 6 ])
      end

      it "mirrors rows for short_edge" do
        expect((0..8).map { |s| described_class.back_slot_for(s, "short_edge") }).to eq([ 6, 7, 8, 3, 4, 5, 0, 1, 2 ])
      end

      it "is its own inverse for every mode" do
        %w[none long_edge short_edge].each do |mode|
          twice = (0..8).map { |s| described_class.back_slot_for(described_class.back_slot_for(s, mode), mode) }
          expect(twice).to eq((0..8).to_a)
        end
      end
    end
  end
end
