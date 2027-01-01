require "rails_helper"

# PdfJobGate: concurrency cap, post-job heap trim, and idle self-restart.
RSpec.describe PdfJobGate do
  before { allow(described_class).to receive(:trim_memory) }

  def with_env(vars)
    old = vars.keys.to_h { |k| [ k, ENV[k] ] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end

  describe ".run" do
    it "yields and returns to idle" do
      ran = false
      described_class.run { ran = true }
      expect(ran).to be true
      expect(described_class.busy?).to be false
    end

    it "releases the slot when the block raises" do
      expect { described_class.run { raise "boom" } }.to raise_error("boom")
      expect(described_class.busy?).to be false
    end

    it "never runs more than PDF_MAX_CONCURRENT_JOBS at once" do
      with_env("PDF_MAX_CONCURRENT_JOBS" => "2") do
        mutex = Mutex.new
        running = 0
        peak = 0
        threads = Array.new(5) do
          Thread.new do
            described_class.run do
              mutex.synchronize { running += 1; peak = [ peak, running ].max }
              sleep 0.05
              mutex.synchronize { running -= 1 }
            end
          end
        end
        threads.each(&:join)
        expect(peak).to eq 2
      end
    end

    it "treats a waiting job as busy and runs it once a slot frees" do
      with_env("PDF_MAX_CONCURRENT_JOBS" => "1") do
        release = Queue.new
        holder = Thread.new { described_class.run { release.pop } }
        sleep 0.05
        waiter_ran = false
        waiter = Thread.new { described_class.run { waiter_ran = true } }
        sleep 0.05
        expect(waiter_ran).to be false
        release << :go
        [ holder, waiter ].each(&:join)
        expect(waiter_ran).to be true
        expect(described_class.busy?).to be false
      end
    end
  end

  describe "idle self-restart" do
    before do
      allow(Process).to receive(:kill)
      allow_any_instance_of(GetProcessMem).to receive(:mb).and_return(450.0)
    end

    # The restart flag is one-shot per process, so reset it between examples.
    after { described_class.instance_variable_set(:@restart_requested, false) }

    it "asks the master for a phased restart when idle and over the limit" do
      with_env("WORKER_RESTART_MB" => "420", "PUMA_CLUSTER_WORKER" => "1") do
        described_class.run { }
        expect(Process).to have_received(:kill).with("USR1", Process.ppid).once
      end
    end

    it "does not restart while another job is still running" do
      with_env("WORKER_RESTART_MB" => "420", "PUMA_CLUSTER_WORKER" => "1", "PDF_MAX_CONCURRENT_JOBS" => "2") do
        release = Queue.new
        other = Thread.new { described_class.run { release.pop } }
        sleep 0.05
        described_class.run { }
        expect(Process).not_to have_received(:kill)
        release << :go
        other.join
      end
    end

    it "does nothing below the limit, when disabled, or outside a cluster worker" do
      with_env("WORKER_RESTART_MB" => "500", "PUMA_CLUSTER_WORKER" => "1") { described_class.run { } }
      with_env("WORKER_RESTART_MB" => "0", "PUMA_CLUSTER_WORKER" => "1") { described_class.run { } }
      with_env("WORKER_RESTART_MB" => "420", "PUMA_CLUSTER_WORKER" => nil) { described_class.run { } }
      expect(Process).not_to have_received(:kill)
    end
  end

  describe ".trim_memory" do
    it "does not raise whether or not malloc_trim exists" do
      allow(described_class).to receive(:trim_memory).and_call_original
      expect { described_class.trim_memory }.not_to raise_error
    end
  end
end
