require "rails_helper"

RSpec.describe "CardImageCache" do
  let(:url) { "https://arkhamdb.com/bundles/cards/01025.png" }
  let(:cache_path) { CardImageCache.path_for(url) }

  # Keep the real cache dir clean between examples: remove just the file(s) this
  # spec touches so we always exercise the miss-then-hit path deterministically.
  before { FileUtils.rm_f(cache_path) }
  after  { FileUtils.rm_f(cache_path) }

  describe ".path_for" do
    it "maps a remote URL to a local path inside the cache dir" do
      expect(cache_path.to_s).to start_with(CardImageCache::CACHE_DIR.to_s)
      expect(File.basename(cache_path)).to eq("01025.png")
    end
  end

  describe ".fetch" do
    it "downloads the image on a miss and writes it to the cache path" do
      # Stub the network read so the test doesn't depend on ArkhamDB.
      fake_bytes = "PNGDATA"
      allow(URI).to receive(:open).and_yield(StringIO.new(fake_bytes))

      returned = CardImageCache.fetch(url)

      expect(returned).to eq(cache_path.to_s)
      expect(File.exist?(cache_path)).to be true
      expect(File.binread(cache_path)).to eq(fake_bytes)
    end

    it "serves from disk on a second call without downloading again (cache hit)" do
      # First call: one download populates the cache.
      allow(URI).to receive(:open).and_yield(StringIO.new("PNGDATA"))
      CardImageCache.fetch(url)

      # Second call must NOT open the network again.
      expect(URI).not_to receive(:open)
      returned = CardImageCache.fetch(url)

      expect(returned).to eq(cache_path.to_s)
    end

    it "returns nil when the download fails" do
      allow(URI).to receive(:open).and_raise(StandardError.new("boom"))
      expect(CardImageCache.fetch(url)).to be_nil
    end
  end

  describe ".prune_stale" do
    it "deletes cached files older than MAX_AGE and keeps fresh ones" do
      FileUtils.mkdir_p(CardImageCache::CACHE_DIR)
      stale = CardImageCache::CACHE_DIR.join("stale_test.png")
      fresh = CardImageCache::CACHE_DIR.join("fresh_test.png")
      File.binwrite(stale, "x")
      File.binwrite(fresh, "x")
      # Backdate the stale file well past MAX_AGE. File.utime needs a plain Time.
      old = (CardImageCache::MAX_AGE + 1.day).ago.to_time
      File.utime(old, old, stale)

      CardImageCache.prune_stale

      expect(File.exist?(stale)).to be false
      expect(File.exist?(fresh)).to be true
    ensure
      FileUtils.rm_f(stale)
      FileUtils.rm_f(fresh)
    end
  end

  describe "size cap" do
    let(:dir) { Pathname.new(Dir.mktmpdir("card_cache_spec")) }

    before { stub_const("CardImageCache::CACHE_DIR", dir) }
    after  { FileUtils.rm_rf(dir) }

    def write_file(name, bytes, age_days:)
      path = dir.join(name)
      File.binwrite(path, "x" * bytes)
      time = age_days.days.ago.to_time
      File.utime(time, time, path)
      path
    end

    it "evicts the least recently used files down to 90% of the limit" do
      oldest = write_file("a.webp", 400, age_days: 3)
      middle = write_file("b.webp", 400, age_days: 2)
      newest = write_file("c.webp", 400, age_days: 1)

      evicted = CardImageCache.enforce_size_limit(limit: 1000) # 1200 bytes -> target 900

      expect(evicted).to eq(1)
      expect(File.exist?(oldest)).to be false
      expect(File.exist?(middle)).to be true
      expect(File.exist?(newest)).to be true
    end

    it "does nothing when under the limit" do
      kept = write_file("a.webp", 400, age_days: 3)

      expect(CardImageCache.enforce_size_limit(limit: 1000)).to eq(0)
      expect(File.exist?(kept)).to be true
    end

    it "is unlimited when no limit is configured" do
      write_file("a.webp", 400, age_days: 3)

      expect(CardImageCache.enforce_size_limit(limit: 0)).to eq(0)
    end

    it "reads the limit from CARD_IMAGE_CACHE_MAX_MB" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("CARD_IMAGE_CACHE_MAX_MB").and_return("2")

      expect(CardImageCache.max_bytes).to eq(2 * 1024 * 1024)
    end

    it "marks a cache hit as recently used so it survives eviction" do
      used = write_file("hit.webp", 400, age_days: 3)
      other = write_file("other.webp", 400, age_days: 2)

      CardImageCache.fetch("https://cdn.arkham.build/hit.webp")
      CardImageCache.enforce_size_limit(limit: 600) # 800 bytes -> must drop one

      expect(File.exist?(used)).to be true
      expect(File.exist?(other)).to be false
    end

    it "logs loudly and returns nil when the disk is full" do
      allow(URI).to receive(:open).and_raise(Errno::ENOSPC)
      allow(Rails.logger).to receive(:error)

      expect(CardImageCache.fetch("https://cdn.arkham.build/full.webp")).to be_nil
      expect(Rails.logger).to have_received(:error).with(/DISK FULL/)
    end
  end
end
