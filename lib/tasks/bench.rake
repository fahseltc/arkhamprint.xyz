# Memory benchmark for the PDF pipeline.
#
#   bin/rails bench:memory                 # every deck/mode in config/memory_bench_decks.yml
#   DECKS=66539,64289 bin/rails bench:memory
#   MODES=fronts bin/rails bench:memory
#   DECKS=64289 MODES=duplex_printshop REPEAT=5 bin/rails bench:memory   # leak check
#
# Runs each case as a real GeneratePdfFromDeckJob (perform_now, in this
# process) and samples memory every SAMPLE_MS while it runs:
#   ruby_peak  - this Ruby process's RSS (what the job logs' mem= shows)
#   cg_peak    - container cgroup anonymous memory, which INCLUDES the
#                ImageMagick `convert` child processes that MiniMagick spawns.
#                This is the number to compare against Render's 512MB cap.
#   cg_max     - kernel-recorded cgroup peak including page cache (upper bound;
#                cache is reclaimable, so this overstates real pressure).
#
# Run it in its own container so nothing else shares the cgroup:
#   docker compose run --rm web bin/rails bench:memory
#
# Results print as a table and are written to tmp/bench/memory-<time>.csv.
# The generated PDFs are deleted afterwards (local storage only).
require "csv"

# Rake output is usually piped to a log; flush each line so progress is visible.
$stdout.sync = true

namespace :bench do
  desc "Generate representative deck PDFs and report peak memory per run"
  task memory: :environment do
    modes = MemBench::MODES

    config     = YAML.load_file(Rails.root.join("config", "memory_bench_decks.yml"))
    only_decks = ENV["DECKS"].to_s.split(",").map(&:strip).reject(&:empty?)
    only_modes = ENV["MODES"].to_s.split(",").map(&:strip).reject(&:empty?)
    sample_s   = ENV.fetch("SAMPLE_MS", "50").to_i / 1000.0

    cases = config.fetch("decks").flat_map do |deck|
      next [] if only_decks.any? && !only_decks.include?(deck["id"].to_s)
      Array(deck["modes"]).filter_map do |mode|
        next if only_modes.any? && !only_modes.include?(mode)
        next warn("Unknown mode #{mode.inspect} for deck #{deck['id']}") unless modes.key?(mode)
        { deck: deck, mode: mode }
      end
    end
    abort "No benchmark cases selected." if cases.empty?
    # REPEAT=n runs the whole selection n times in the same process, to tell a
    # leak (baseline keeps climbing) from a heap high-water mark (it levels off).
    cases *= [ ENV.fetch("REPEAT", "1").to_i, 1 ].max

    MemBench.go_offline!
    cgroup = MemBench::Cgroup.new
    puts "image_source=#{Rails.application.config.card_image_source} env=#{Rails.env} " \
         "cgroup=#{cgroup.description} limit=#{cgroup.limit_mb || '?'}MB"

    results = cases.map do |c|
      deck = c[:deck]
      print "#{deck['id']} #{c[:mode]} ... "
      result = MemBench.run_case(deck, modes[c[:mode]], cgroup, sample_s)
      puts result[:status] == "completed" ? "#{result[:seconds]}s cg_peak=#{result[:cg_peak]}MB" : "#{result[:status]} #{result[:error]}"
      result.merge(deck: deck["id"], label: deck["label"], mode: c[:mode])
    end

    MemBench.print_table(results, cgroup)
    path = MemBench.write_csv(results)
    puts "\nWrote #{path}"
  end
end

namespace :bench do
  # Long-running check: does memory keep climbing as one process serves job
  # after job (a leak), or level off (heap high-water)? Mimics production,
  # where a single Puma process runs every job on its async thread pool.
  #
  #   bin/rails bench:soak                             # 6 rounds, 1 job at a time
  #   ROUNDS=10 CONCURRENCY=3 bin/rails bench:soak     # 3 at once, like Puma's 3 threads
  #
  # A round runs every deck/mode in config/memory_bench_decks.yml once, then
  # waits until all jobs are done and records idle memory (cgroup anon, which
  # includes ImageMagick children) WITHOUT forcing GC, i.e. what the process
  # holds between requests. Rounds are identical work, so they compare like
  # for like. Pass/fail:
  #   GROWTH_LIMIT_MB (default 40)  - median idle memory of the last third of
  #                                   rounds minus that of rounds 2..third
  #                                   (round 1 is warm-up and excluded)
  #   PEAK_LIMIT_MB   (default 450) - highest sampled memory; Render kills at 512
  # Exits non-zero on failure. Writes tmp/bench/soak-<time>.csv (one row per job).
  desc "Run rounds of PDF jobs in one process and fail if idle memory keeps growing"
  task soak: :environment do
    rounds       = [ ENV.fetch("ROUNDS", "6").to_i, 3 ].max
    concurrency  = [ ENV.fetch("CONCURRENCY", "1").to_i, 1 ].max
    growth_limit = ENV.fetch("GROWTH_LIMIT_MB", "40").to_f
    peak_limit   = ENV.fetch("PEAK_LIMIT_MB", "450").to_f
    sample_s     = ENV.fetch("SAMPLE_MS", "50").to_i / 1000.0

    config = YAML.load_file(Rails.root.join("config", "memory_bench_decks.yml"))
    combos = config.fetch("decks").flat_map { |d| Array(d["modes"]).map { |m| [ d, m ] } }

    MemBench.go_offline!
    cgroup = MemBench::Cgroup.new
    abort "bench:soak needs cgroup memory stats (run it in Docker)." unless cgroup.anon_mb
    puts "soak: rounds=#{rounds} x #{combos.size} jobs, concurrency=#{concurrency}, " \
         "image_source=#{Rails.application.config.card_image_source} env=#{Rails.env} " \
         "limit=#{cgroup.limit_mb || '?'}MB MALLOC_ARENA_MAX=#{ENV['MALLOC_ARENA_MAX'] || 'unset'}"

    start_mb = cgroup.anon_mb.round
    peak     = start_mb
    running  = true
    sampler  = Thread.new do
      while running
        peak = [ peak, cgroup.anon_mb ].max
        sleep sample_s
      end
    end

    rows = []
    idle = []
    (1..rounds).each do |round|
      queue = Queue.new
      combos.each { |c| queue << c }
      round_peak = 0
      t_round = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      mutex = Mutex.new
      Array.new(concurrency) do
        Thread.new do
          loop do
            deck, mode = (queue.pop(true) rescue break)
            t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            status, error = MemBench.run_job(deck, MemBench::MODES.fetch(mode))
            mutex.synchronize do
              rows << { round: round, deck: deck["id"], mode: mode, status: status, error: error,
                        seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(1) }
            end
          end
        end
      end.each(&:join)
      round_peak = peak.round
      idle_mb    = cgroup.anon_mb.round
      idle << idle_mb
      rows.select { |r| r[:round] == round }.each { |r| r[:idle_after_round_mb] = idle_mb }
      failed = rows.count { |r| r[:round] == round && r[:status] != "completed" }
      puts format("round %2d/%d  %5.1fs  idle=%4dMB  ruby=%4dMB  peak_so_far=%4dMB%s",
                  round, rounds, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t_round,
                  idle_mb, MemBench.ruby_mb.round, round_peak, failed.positive? ? "  FAILED_JOBS=#{failed}" : "")
    end
    running = false
    sampler.join

    third  = [ rounds / 3, 1 ].max
    early  = MemBench.median(idle[1, third])
    late   = MemBench.median(idle.last(third))
    growth = late - early
    failed = rows.count { |r| r[:status] != "completed" }

    puts "\nstart=#{start_mb}MB  idle median: early rounds=#{early}MB last rounds=#{late}MB  " \
         "growth=#{growth.round}MB (limit #{growth_limit.round})  peak=#{peak.round}MB (limit #{peak_limit.round})  failed_jobs=#{failed}"
    path = MemBench.write_csv(rows, prefix: "soak")
    puts "Wrote #{path}"

    problems = []
    problems << "idle memory grew #{growth.round}MB from early to late rounds" if growth > growth_limit
    problems << "peak #{peak.round}MB exceeded #{peak_limit.round}MB" if peak > peak_limit
    problems << "#{failed} job(s) did not complete" if failed.positive?
    rows.select { |r| r[:error] }.first(5).each { |r| puts "  #{r[:deck]} #{r[:mode]}: #{r[:error]}" }
    if problems.any?
      puts "SOAK FAILED: #{problems.join('; ')}"
      exit 1
    end
    puts "SOAK PASSED"
  end
end

namespace :bench do
  # Saves each benchmark deck's card list and per-card metadata from ArkhamDB
  # to spec/fixtures/bench/, so bench:memory and bench:soak can run without
  # ArkhamDB (they still download images from the configured image source).
  # Re-run when you change config/memory_bench_decks.yml.
  desc "Snapshot benchmark decks + card metadata from ArkhamDB into fixtures"
  task snapshot: :environment do
    config = YAML.load_file(Rails.root.join("config", "memory_bench_decks.yml"))
    decks  = {}
    config.fetch("decks").each do |d|
      type = d["deck_type"] || "decklist"
      resp = MemBench.with_retries("deck #{d['id']}") { HTTParty.get(ArkhamDbHelper::DECK_API_PATHS.fetch(type) + d["id"].to_s, timeout: 30) }.parsed_response
      raise "Deck #{d['id']} did not return JSON slots" unless resp.is_a?(Hash) && resp["slots"].is_a?(Hash)
      decks[d["id"].to_s] = resp.slice("id", "name", "investigator_code", "investigator_name", "slots")
      puts "deck #{d['id']}: #{resp['investigator_name']}, #{resp['slots'].values.sum} cards"
    end

    ids = decks.values.flat_map { |deck| [ deck["investigator_code"], *deck["slots"].keys ] }.compact
    ids += ArkhamDbHelper.bonded_cards_for(ids).keys
    # ArkhamDB refuses connections under heavier parallel load, so keep this
    # gentle (3 at a time) and retry with backoff.
    cards = {}
    ids.uniq.sort.each_slice(3) do |slice|
      slice.map do |id|
        Thread.new do
          resp = MemBench.with_retries("card #{id}") { HTTParty.get("https://arkhamdb.com/api/public/card/#{id}", timeout: 30) }
          [ id, resp.parsed_response.slice("double_sided", "backimagesrc", "faction_code") ]
        end
      end.each { |t| id, meta = t.value; cards[id] = meta }
      puts "  cards #{cards.size}/#{ids.uniq.size}" if (cards.size % 30).between?(0, 2)
    end

    path = MemBench::FIXTURE
    FileUtils.mkdir_p(path.dirname)
    File.write(path, JSON.pretty_generate({ "generated_at" => Time.now.utc.iso8601, "decks" => decks, "cards" => cards }))
    puts "Wrote #{path} (#{decks.size} decks, #{cards.size} cards)"
  end
end

module MemBench
  module_function

  FIXTURE = Rails.root.join("spec", "fixtures", "bench", "arkhamdb_snapshot.json")

  # Retries a block returning an HTTParty response on network errors and
  # non-200s (ArkhamDB intermittently refuses connections / returns 500).
  def with_retries(what, attempts: 6)
    attempts.times do |i|
      begin
        resp = yield
        return resp if resp.code == 200
        err = "HTTP #{resp.code}"
      rescue StandardError => e
        err = "#{e.class}: #{e.message}"
      end
      raise "#{what}: #{err} after #{attempts} attempts" if i == attempts - 1
      puts "  retry #{what} in #{2**i}s (#{err})"
      sleep 2**i
    end
  end

  # Serves deck lists and card metadata from the snapshot instead of ArkhamDB,
  # so results don't depend on ArkhamDB being up. Image downloads are not
  # stubbed. Disable with BENCH_ONLINE=1. Returns true when offline mode is on.
  def go_offline!
    return false if ENV["BENCH_ONLINE"].present? || !File.exist?(FIXTURE)
    snap = JSON.parse(File.read(FIXTURE))

    snap["cards"].each do |id, c|
      double = c["double_sided"] == true
      back = if double && c["backimagesrc"].present?
        if Rails.application.config.card_image_source == :arkham_build
          ArkhamDbHelper.get_card_image_url("#{id}b")
        else
          "https://arkhamdb.com#{c['backimagesrc']}"
        end
      end
      ArkhamDbHelper::CARD_META_CACHE[id] = { double_sided: double, back_image_url: back, faction_code: c["faction_code"].to_s }
    end

    decks = snap["decks"]
    ArkhamDbHelper.singleton_class.prepend(Module.new do
      define_method(:fetch_deck) do |deck_id, deck_type = "decklist"|
        deck = decks[deck_id.to_s] or return super(deck_id, deck_type)
        slots = deck["slots"].compact.reject { |id, _| id == "01000" }
        inv   = deck["investigator_code"]
        { cards: inv ? { inv => 1 }.merge(slots) : slots, investigator_code: inv }
      end
    end)
    puts "offline: ArkhamDB deck lists + card metadata from #{FIXTURE.relative_path_from(Rails.root)} (#{snap['generated_at']})"
    true
  end

  MODES = {
    "fronts"           => { "print_backs" => false, "card_spacing" => "home", "duplex_mode" => "none" },
    "duplex_printshop" => { "print_backs" => true, "card_spacing" => "printshop", "duplex_mode" => "long_edge" }
  }.freeze

  # Runs one deck job to completion and deletes its output. Returns [status, error].
  def run_job(deck, mode_params)
    pdf_job = PdfJob.create!(status: "pending")
    params  = mode_params.merge("deck_id" => deck["id"].to_s, "deck_type" => deck["deck_type"] || "decklist", "cut_marks" => true)
    error   = nil
    begin
      GeneratePdfFromDeckJob.perform_now(pdf_job.id, params)
    rescue StandardError => e
      error = "#{e.class}: #{e.message}"
    end
    job = PdfJob.find(pdf_job.id)
    output_stats(job.file_url)
    job.delete! rescue nil
    [ job.status, error || job.error_message.presence ]
  end

  def median(values)
    return 0 if values.empty?
    s = values.sort
    mid = s.size / 2
    s.size.odd? ? s[mid] : ((s[mid - 1] + s[mid]) / 2.0).round
  end

  def run_case(deck, mode_params, cgroup, sample_s)
    GC.start(full_mark: true, immediate_sweep: true)
    cgroup.reset_peak
    baseline = { ruby: ruby_mb, cg: cgroup.anon_mb }
    peaks    = baseline.dup
    running  = true
    sampler  = Thread.new do
      while running
        peaks[:ruby] = [ peaks[:ruby], ruby_mb ].max
        cg = cgroup.anon_mb
        peaks[:cg] = [ peaks[:cg], cg ].max if cg
        sleep sample_s
      end
    end

    pdf_job = PdfJob.create!(status: "pending")
    params  = mode_params.merge("deck_id" => deck["id"].to_s, "deck_type" => deck["deck_type"] || "decklist", "cut_marks" => true)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error   = nil
    begin
      GeneratePdfFromDeckJob.perform_now(pdf_job.id, params)
    rescue StandardError => e
      error = "#{e.class}: #{e.message}"
    end
    seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)
    running = false
    sampler.join

    job = PdfJob.find(pdf_job.id)
    images, size_mb = output_stats(job.file_url)
    {
      status: job.status, error: error || job.error_message.presence,
      seconds: seconds, images: job.max_progress, pdf_mb: size_mb, pages: images,
      ruby_base: baseline[:ruby]&.round, ruby_peak: peaks[:ruby]&.round,
      cg_base: baseline[:cg]&.round, cg_peak: peaks[:cg]&.round,
      cg_max: cgroup.peak_mb&.round
    }
  ensure
    running = false
    sampler&.join
  end

  # Returns [page_count, size_mb] for a locally stored PDF and deletes it.
  def output_stats(file_url)
    return [ nil, nil ] unless file_url.to_s.start_with?("local:")
    path = Rails.root.join("tmp", "pdf_output", file_url.delete_prefix("local:"))
    return [ nil, nil ] unless File.exist?(path)
    size  = (File.size(path) / 1024.0 / 1024).round(1)
    pages = HexaPDF::Document.open(path.to_s).pages.count rescue nil
    File.delete(path)
    [ pages, size ]
  end

  def ruby_mb
    GetProcessMem.new.mb
  end

  def print_table(results, cgroup)
    cols = %i[deck mode status images pages pdf_mb seconds ruby_peak cg_base cg_peak cg_max]
    rows = results.map { |r| cols.map { |c| r[c].to_s } }
    widths = cols.each_with_index.map { |c, i| ([ c.to_s.size ] + rows.map { |row| row[i].size }).max }
    puts
    puts cols.each_with_index.map { |c, i| c.to_s.ljust(widths[i]) }.join("  ")
    rows.each { |row| puts row.each_with_index.map { |v, i| v.ljust(widths[i]) }.join("  ") }
    limit = cgroup.limit_mb
    worst = results.filter_map { |r| r[:cg_peak] }.max
    puts "\nWorst cg_peak: #{worst}MB of #{limit}MB limit (#{(worst.to_f / limit * 100).round}%)" if worst && limit
    results.select { |r| r[:error] }.each { |r| puts "#{r[:deck]} #{r[:mode]}: #{r[:error]}" }
  end

  def write_csv(results, prefix: "memory")
    dir = Rails.root.join("tmp", "bench")
    FileUtils.mkdir_p(dir)
    path = dir.join("#{prefix}-#{Time.now.strftime('%Y%m%d-%H%M%S')}.csv")
    keys = results.first.keys
    CSV.open(path, "w") do |csv|
      csv << keys
      results.each { |r| csv << keys.map { |k| r[k] } }
    end
    path
  end

  # Reads container memory from cgroup v2 (/sys/fs/cgroup/memory.*) or v1
  # (/sys/fs/cgroup/memory/memory.*). Every method returns nil when the files
  # aren't there (e.g. running outside a container).
  class Cgroup
    V2 = "/sys/fs/cgroup".freeze
    V1 = "/sys/fs/cgroup/memory".freeze

    def initialize
      @version = if File.exist?("#{V2}/memory.current") then 2
      elsif File.exist?("#{V1}/memory.usage_in_bytes") then 1
      end
    end

    def description
      @version ? "v#{@version}" : "none"
    end

    # Anonymous (non-cache) memory for the whole cgroup, all processes.
    def anon_mb
      stat = read_stat
      bytes = @version == 2 ? stat["anon"] : (stat["total_rss"] || stat["rss"])
      bytes && bytes / 1024.0 / 1024
    end

    def peak_mb
      bytes = read_int(@version == 2 ? "#{V2}/memory.peak" : "#{V1}/memory.max_usage_in_bytes")
      bytes && bytes / 1024.0 / 1024
    end

    def limit_mb
      raw = File.read(@version == 2 ? "#{V2}/memory.max" : "#{V1}/memory.limit_in_bytes").strip rescue nil
      return nil if raw.nil? || raw == "max" || raw.to_i > 1 << 50
      raw.to_i / 1024 / 1024
    end

    # Best effort: needs a writable cgroup fs, which containers often lack.
    def reset_peak
      path = @version == 2 ? "#{V2}/memory.peak" : "#{V1}/memory.max_usage_in_bytes"
      File.write(path, "0") if @version
    rescue StandardError
      nil
    end

    private

    def read_stat
      path = @version == 2 ? "#{V2}/memory.stat" : "#{V1}/memory.stat"
      File.foreach(path).to_h { |l| k, v = l.split; [ k, v.to_i ] }
    rescue StandardError
      {}
    end

    def read_int(path)
      Integer(File.read(path).strip)
    rescue StandardError
      nil
    end
  end
end
