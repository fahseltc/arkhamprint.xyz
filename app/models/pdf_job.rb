require "redis"
require "securerandom"
require "json"

class PdfJob
  # warnings: non-fatal problems the user should see with a completed job, as an
  # array of { "card" =>, "copies" =>, "reason" => } (cards left blank in the PDF).
  attr_accessor :id, :status, :file_url, :error_message, :job_jid, :current_progress, :max_progress, :warnings


  def initialize(attributes = {})
    @id = attributes[:id] || SecureRandom.uuid
    @status = attributes[:status] || "pending"
    @file_url = attributes[:file_url]
    @error_message = attributes[:error_message]
    @job_jid = attributes[:job_jid]
    @current_progress = attributes[:current_progress] || 0
    @max_progress = attributes[:max_progress] || 0
    @warnings = attributes[:warnings] || []
  end

  def self.create!(attributes = {})
    job = new(attributes)
    job.save!
    job
  end

  # First 8 characters of a job id — short enough to scan in logs, long enough
  # to stay unique in practice. Used for all log tagging.
  def self.short_id(id)
    id.to_s[0, 8]
  end

  def short_id
    self.class.short_id(id)
  end

  def self.find(id)
    case Rails.application.config.save_data_mode
    when :redis
      data = redis.hgetall(redis_key(id))
      raise "PdfJob not found" if data.empty?

    when :file
      file_path = Rails.root.join("tmp", "jobdata", "#{id}.json")
      # Rails.logger.info("Trying to open file: #{file_path}")
      raise "PdfJob not found" unless File.exist?(file_path)

      data = JSON.parse(File.read(file_path))
    else
      raise "Unknown save_data_mode: #{Rails.application.config.save_data_mode.inspect}"
    end

  new(
    id: id,
    status: data["status"],
    file_url: data["file_url"],
    error_message: data["error_message"],
    job_jid: data["job_jid"],
    current_progress: data["current_progress"].to_i,
    max_progress: data["max_progress"].to_i,
    warnings: parse_warnings(data["warnings"])
  )
  end

  def update!(attributes = {})
    attributes.each do |k, v|
      send("#{k}=", v) if respond_to?("#{k}=")
    end
    save!
  end

  def save!
    data = {
      "status" => status || "",
      "file_url" => file_url || "",
      "error_message" => error_message || "",
      "job_jid" => job_jid || "",
      "current_progress" => current_progress || 0,
      "max_progress" => max_progress || 0,
      "warnings" => (warnings || []).to_json
    }
    case Rails.application.config.save_data_mode
    when :redis
      self.class.redis.hmset(self.class.redis_key(id), *data.to_a.flatten)
    when :file
      require "json"
      dir_path = Rails.root.join("tmp", "jobdata")
      FileUtils.mkdir_p(dir_path)  unless Dir.exist?(dir_path)

      file_path = dir_path.join("#{id}.json")
      # Rails.logger.info("Saving file #{file_path}...")

      File.atomic_write(file_path) do |f|
        f.write(JSON.pretty_generate(data))
      end
    end
  end

  def delete!
    case Rails.application.config.save_data_mode
    when :redis
      self.class.redis.del(self.class.redis_key(id))

    when :file
      file_path = Rails.root.join("tmp", "jobdata", "#{id}.json")
      File.delete(file_path) if File.exist?(file_path)
    else
      raise "Unknown save_data_mode: #{Rails.application.config.save_data_mode.inspect}"
    end
  end

  private

  # Warnings are stored as a JSON string (Redis hash values must be strings).
  # Records saved before this field existed have none.
  def self.parse_warnings(raw)
    return [] if raw.blank?

    raw.is_a?(Array) ? raw : JSON.parse(raw)
  rescue JSON::ParserError
    []
  end

  def self.redis_key(id)
    "pdf_job:#{id}"
  end

  def self.redis
    @redis ||= Redis.new(url: ENV.fetch("REDIS_URL", "redis://localhost:6379/0"))
  end
end
