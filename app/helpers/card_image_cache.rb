require "uri"
require "open-uri"

module CardImageCache
  # Defaults to tmp/ (wiped on every Render deploy/restart). Set
  # CARD_IMAGE_CACHE_DIR to a persistent disk path (e.g.
  # /var/data/card_image_cache on Render) to keep the cache across deploys.
  CACHE_DIR = Pathname.new(ENV["CARD_IMAGE_CACHE_DIR"].presence || Rails.root.join("tmp", "card_image_cache"))
  # Images older than this are considered stale and re-fetched on next use.
  # ArkhamDB card art is essentially permanent, so 30 days is conservative.
  MAX_AGE = 90.days
  # Optional size cap in MB (env CARD_IMAGE_CACHE_MAX_MB; unset/0 = unlimited).
  # Set it to ~85-90% of the disk so a full disk can never make downloads fail
  # (a failed download drops the card from the PDF). When the cache grows past
  # the cap, the least recently used files are deleted down to EVICT_TO_RATIO.
  EVICT_TO_RATIO = 0.9
  # Minimum seconds between size checks (a check stats every cached file).
  ENFORCE_INTERVAL = 30
  ENFORCE_MUTEX = Mutex.new
  # When the cache cannot take a new image even after eviction, the image is
  # written here instead (the ephemeral app disk, NOT the persistent cache disk)
  # and deleted as soon as PdfHelper has opened it, so a full cache never costs
  # a card in the PDF.
  OVERFLOW_DIR = Rails.root.join("tmp", "card_image_overflow")
  OVERFLOW_MAX_AGE = 1.hour
  # Free at least this much extra (beyond the image itself) when evicting after
  # a failed write, so the next few downloads do not each trigger an eviction.
  EVICT_HEADROOM_BYTES = 20 * 1024 * 1024
  @last_enforced_at = nil

  def self.max_bytes
    ENV["CARD_IMAGE_CACHE_MAX_MB"].to_i * 1024 * 1024
  end

  # Returns a local filesystem path for the given remote image URL, fetching
  # and caching it if not already present. Returns nil if the image can't be
  # fetched (same contract as PdfHelper.open_card_image).
  def self.fetch(url)
    Thread.current[:card_image_cache_error] = nil
    FileUtils.mkdir_p(CACHE_DIR)
    cache_path = path_for(url)

    if cache_hit?(cache_path)
      Rails.logger.info("CardImageCache hit: #{cache_path.basename}")
      # Refresh mtime so size-cap eviction is least-recently-USED, not oldest-
      # downloaded (a popular card must not be evicted just because it is old).
      FileUtils.touch(cache_path) rescue nil
      return cache_path.to_s
    end

    Rails.logger.info("CardImageCache miss: #{url}")
    result = download_to_cache(url, cache_path)
    enforce_size_limit_throttled if result
    result
  end

  # Why the most recent #fetch on this thread returned nil, in plain words for
  # the end user (shown in the PDF job's "missing cards" warning). nil after a
  # successful fetch.
  def self.last_error
    Thread.current[:card_image_cache_error]
  end

  # Deletes least-recently-used files until the cache is at most
  # EVICT_TO_RATIO of `limit` bytes. No-op when unlimited or under the cap.
  # Returns the number of files evicted.
  def self.enforce_size_limit(limit: max_bytes)
    return 0 unless limit.positive? && Dir.exist?(CACHE_DIR)

    files = cached_files
    total = files.sum { |_, _, size| size }
    return 0 if total <= limit

    evicted, total = evict_oldest(files, total - (limit * EVICT_TO_RATIO).to_i)
    Rails.logger.info("CardImageCache evicted #{evicted} file(s) to stay under #{limit / 1024 / 1024}MB (now #{total / 1024 / 1024}MB)")
    evicted
  end

  # [path, mtime, size] for every cached file, least recently used first.
  def self.cached_files
    return [] unless Dir.exist?(CACHE_DIR)

    Dir.glob(CACHE_DIR.join("*")).filter_map do |path|
      stat = File.stat(path)
      [ path, stat.mtime, stat.size ] if stat.file?
    rescue SystemCallError
      nil
    end.sort_by { |_, mtime, _| mtime }
  end

  # Deletes files (oldest first) until at least `bytes_to_free` bytes are freed.
  # Returns [files_deleted, new_total_bytes].
  def self.evict_oldest(files, bytes_to_free)
    total = files.sum { |_, _, size| size }
    freed = 0
    evicted = 0
    files.each do |path, _, size|
      break if freed >= bytes_to_free

      begin
        File.delete(path)
        freed += size
        evicted += 1
      rescue SystemCallError
        next
      end
    end
    [ evicted, total - freed ]
  end

  # True when `path` is a temporary overflow copy rather than a cached file.
  def self.overflow?(path)
    path.to_s.start_with?(OVERFLOW_DIR.to_s)
  end

  # Deletes an overflow copy once the caller has finished with it. No-op for
  # normal cached files and nil.
  def self.discard_overflow(path)
    File.delete(path) if path && overflow?(path) && File.exist?(path)
  rescue SystemCallError
    nil
  end

  def self.enforce_size_limit_throttled
    return unless max_bytes.positive?

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    run = ENFORCE_MUTEX.synchronize do
      next false if @last_enforced_at && now - @last_enforced_at < ENFORCE_INTERVAL

      @last_enforced_at = now
      true
    end
    enforce_size_limit if run
  end

  # Local path this URL maps to. Public so callers can check existence cheaply.
  def self.path_for(url)
    filename = File.basename(URI.parse(url).path)
    CACHE_DIR.join(filename)
  end

  # Remove cached images older than MAX_AGE. Called by the cleanup cron job.
  def self.prune_stale
    return unless Dir.exist?(CACHE_DIR)

    pruned = 0
    Dir.glob(CACHE_DIR.join("*")).each do |file|
      if File.mtime(file) < MAX_AGE.ago
        File.delete(file)
        pruned += 1
      end
    end
    Rails.logger.info("CardImageCache pruned #{pruned} stale file(s)")
    prune_overflow
  end

  # Safety net: overflow copies are normally deleted right after use, but a
  # crashed job could leave some behind.
  def self.prune_overflow
    return unless Dir.exist?(OVERFLOW_DIR)

    Dir.glob(OVERFLOW_DIR.join("*")).each do |file|
      File.delete(file) if File.mtime(file) < OVERFLOW_MAX_AGE.ago
    rescue SystemCallError
      next
    end
  end

  private

  def self.cache_hit?(path)
    File.exist?(path) && File.mtime(path) > MAX_AGE.ago
  end

  # Saves downloaded bytes and returns a usable path. Tries the cache; if the
  # disk is full it evicts least-recently-used files and retries once; if it is
  # still full the image goes to the overflow dir for this job only. Either way
  # the caller gets the image.
  def self.store(body, cache_path)
    write_cache_file(body, cache_path)
  rescue Errno::ENOSPC
    Rails.logger.warn("CardImageCache disk full writing #{cache_path.basename}; evicting least recently used files")
    evict_oldest(cached_files, body.bytesize + EVICT_HEADROOM_BYTES)
    begin
      write_cache_file(body, cache_path)
    rescue Errno::ENOSPC
      Rails.logger.error("CardImageCache still full after eviction; using overflow copy of #{cache_path.basename}")
      write_overflow(body, cache_path)
    end
  end

  # Writes to a .tmp sidecar first, then atomically renames so concurrent
  # threads never read a partially-written file.
  def self.write_cache_file(body, cache_path)
    tmp_path = Pathname.new("#{cache_path}.tmp")
    tmp_path.binwrite(body)
    File.rename(tmp_path, cache_path)
    cache_path.to_s
  ensure
    FileUtils.rm_f(tmp_path) if tmp_path
  end

  # Unique name so concurrent jobs fetching the same card never share (and
  # delete) each other's copy.
  def self.write_overflow(body, cache_path)
    FileUtils.mkdir_p(OVERFLOW_DIR)
    path = OVERFLOW_DIR.join("#{SecureRandom.hex(4)}_#{cache_path.basename}")
    path.binwrite(body)
    path.to_s
  end

  def self.download_to_cache(url, cache_path)
    tmp_path = Pathname.new("#{cache_path}.tmp")

    body = URI.open(url, read_timeout: 15, &:read)  # rubocop:disable Security/Open
    store(body, cache_path)
  rescue OpenURI::HTTPError => e
    # CDN miss: fall back to the ArkhamDB image for the same card.
    if (fallback = ArkhamDbHelper.arkhamdb_fallback_url(url))
      Rails.logger.info("CardImageCache: #{url} not on CDN (#{e.message}), falling back to #{fallback}")
      fb_path = path_for(fallback)
      return cache_hit?(fb_path) ? fb_path.to_s : download_to_cache(fallback, fb_path)
    end
    # Try .jpg fallback (same logic as open_card_image)
    if url.end_with?(".png")
      jpg_url = url.sub(/\.png$/, ".jpg")
      jpg_path = path_for(jpg_url)
      return download_to_cache(jpg_url, jpg_path)
    end
    Rails.logger.warn("CardImageCache failed to fetch #{url}: #{e.message}")
    Thread.current[:card_image_cache_error] =
      e.message.start_with?("404") ? "image not found on the card image servers (HTTP 404)" : "card image server error (HTTP #{e.message})"
    nil
  rescue Errno::ENOSPC
    # Even the overflow disk is full: the card will be missing from the PDF.
    Rails.logger.error("CardImageCache DISK FULL (cache and overflow) writing #{url}")
    Thread.current[:card_image_cache_error] = "the server ran out of disk space"
    nil
  rescue StandardError => e
    Rails.logger.warn("CardImageCache error for #{url}: #{e.class}: #{e.message}")
    Thread.current[:card_image_cache_error] = "the image could not be downloaded (#{e.class})"
    nil
  ensure
    tmp_path.delete if tmp_path.exist? rescue nil
  end
end
