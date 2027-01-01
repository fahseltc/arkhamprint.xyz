require "fiddle"

# Memory guard around PDF jobs. Jobs run on the ActiveJob :async thread pool
# inside the Puma worker, so job memory competes with web memory under
# Render's 512MB cap. Three things live here, all process-local:
#
# 1. Concurrency cap. At most PDF_MAX_CONCURRENT_JOBS (default 2) jobs render
#    at once; the rest wait (their PdfJob stays "pending"). Waiting happens
#    BEFORE the job loads its PdfJob record, so a job that sat in line never
#    writes a stale snapshot over a "cancelled" status.
# 2. Heap trim. After every job: full GC, then glibc malloc_trim(0) to hand
#    freed-but-retained heap back to the OS. Ruby/ImageMagick churn leaves the
#    RSS ratcheting up otherwise. No-op where malloc_trim doesn't exist
#    (macOS, Windows, musl).
# 3. Idle self-restart. If the worker is idle (no running OR waiting job) and
#    its RSS is still over WORKER_RESTART_MB after trimming, it asks the Puma
#    master for a phased restart (SIGUSR1), which replaces the worker. Never
#    fires while a job is running, so no PDF is lost to it. Only active in a
#    Puma cluster worker (config/puma.rb sets PUMA_CLUSTER_WORKER in
#    on_worker_boot) and defaults to 420MB in production, off elsewhere.
module PdfJobGate
  DEFAULT_MAX_CONCURRENT = 2
  DEFAULT_RESTART_MB = 420

  @mutex = Mutex.new
  @cond = ConditionVariable.new
  @active = 0
  @waiting = 0
  @restart_requested = false

  class << self
    def max_concurrent
      [ ENV.fetch("PDF_MAX_CONCURRENT_JOBS", DEFAULT_MAX_CONCURRENT).to_i, 1 ].max
    end

    # 0 (or negative) disables the self-restart.
    def restart_threshold_mb
      ENV.fetch("WORKER_RESTART_MB") { Rails.env.production? ? DEFAULT_RESTART_MB : 0 }.to_f
    end

    # Runs the block once a slot is free; always trims afterwards.
    def run
      acquire
      begin
        yield
      ensure
        release
      end
    end

    # True when a job is running or waiting for a slot.
    def busy?
      @mutex.synchronize { @active + @waiting > 0 }
    end

    # Returns freed heap to the OS. Returns malloc_trim's result, or nil when
    # unavailable.
    def trim_memory
      GC.start(full_mark: true, immediate_sweep: true)
      fn = malloc_trim_function
      fn ? fn.call(0) : nil
    end

    private

    def acquire
      @mutex.synchronize do
        @waiting += 1
        begin
          @cond.wait(@mutex) while @active >= max_concurrent
        ensure
          @waiting -= 1
        end
        @active += 1
      end
    end

    def release
      idle = @mutex.synchronize do
        @active -= 1
        @cond.signal
        @active + @waiting == 0
      end
      after_job(idle)
    rescue => e
      # Housekeeping must never mask the job's own outcome.
      Rails.logger.warn("PdfJobGate after-job housekeeping failed: #{e.class}: #{e.message}")
    end

    def after_job(idle)
      before = current_mb
      trim_memory
      Rails.logger.info("Trimmed memory idle=#{idle} mem=#{before}MB->#{current_mb}MB")
      restart_worker_if_needed if idle
    end

    def restart_worker_if_needed
      limit = restart_threshold_mb
      return unless limit.positive? && ENV["PUMA_CLUSTER_WORKER"] == "1"
      return if current_mb < limit

      claimed = @mutex.synchronize do
        next false if @restart_requested || @active + @waiting > 0
        @restart_requested = true
      end
      return unless claimed

      Rails.logger.warn("Worker idle at mem=#{current_mb}MB (limit #{limit}MB); requesting phased restart")
      Process.kill("USR1", Process.ppid)
    end

    def current_mb
      GetProcessMem.new.mb.round(1)
    end

    def malloc_trim_function
      return @malloc_trim_function unless @malloc_trim_function.nil?

      @malloc_trim_function =
        begin
          Fiddle::Function.new(Fiddle::Handle::DEFAULT["malloc_trim"], [ Fiddle::TYPE_SIZE_T ], Fiddle::TYPE_INT)
        rescue Fiddle::DLError
          false
        end
    end
  end
end
