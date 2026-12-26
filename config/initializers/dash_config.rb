# Configuration for DASH Audio Server

# Create a struct for configuration
DashConfig = Struct.new(
 :music_dir,
 :dash_dir,
 :allowed_exts,
 :max_workers,
 :ffmpeg_path,
 :mp4box_path,
 :audio_bitrates,
 :segment_duration,
 :ffprobe_path,
 :ffmpeg_timeout,
 :ffprobe_timeout
)

# Initialize the configuration
Rails.application.config.dash_config = DashConfig.new

# Set default values for configuration
config = Rails.application.config.dash_config

# Music directory
config.music_dir = ENV["MUSIC_DIR"] || Rails.root.join("music_library")

# Directory for DASH content
config.dash_dir = ENV["DASH_DIR"] || Rails.root.join("public", "dash")

# Allowed extensions for audio files
config.allowed_exts = [ ".mp3", ".flac", ".wav", ".ogg", ".m4a" ]

# Maximum number of workers for parallel processing
config.max_workers = ENV["MAX_WORKERS"] ? ENV["MAX_WORKERS"].to_i : Concurrent.processor_count

# Paths for ffmpeg (conversion), ffprobe (metadata) and MP4Box
config.ffmpeg_path = ENV["FFMPEG_PATH"] || "ffmpeg"
config.ffprobe_path = ENV["FFPROBE_PATH"] || "ffprobe"
config.mp4box_path = "MP4Box"

# Time limits in seconds, after which the command is killed. A conversion of a
# long track legitimately takes a while; reading tags does not.
seconds = ->(value, default) { value.to_f.positive? ? value.to_f : default }
config.ffmpeg_timeout = seconds.call(ENV["FFMPEG_TIMEOUT"], 3600)
config.ffprobe_timeout = seconds.call(ENV["FFPROBE_TIMEOUT"], 30)

# Audio bitrates for adaptation
config.audio_bitrates = [ "512k", "256k", "90k" ]

# Segment duration in seconds
config.segment_duration = 4

# Check that necessary executables are available
{ "FFmpeg" => config.ffmpeg_path, "ffprobe" => config.ffprobe_path }.each do |name, path|
  if system(path.to_s, "-version", out: File::NULL, err: File::NULL).nil?
    Rails.logger.warn "Warning: #{name} was not found (#{path}). " \
                      "Conversions and metadata extraction need it."
  else
    Rails.logger.info "#{name} found: #{path}"
  end
end

# Ensure necessary directories exist
FileUtils.mkdir_p(config.dash_dir) unless Dir.exist?(config.dash_dir)
# A relative music directory is relative to the application directory, not
# to wherever the process was started from (see Track.absolute_path)
music_dir = Rails.root.join(config.music_dir)
FileUtils.mkdir_p(music_dir) unless Dir.exist?(music_dir)

Rails.logger.info "DASH Config: Music dir: #{config.music_dir}"
Rails.logger.info "DASH Config: DASH dir: #{config.dash_dir}"

# Content types for DASH/HLS files, used both by the /dash route and by the
# static file server. Rack does not know about .m4s segments out of the box.
Rack::Mime::MIME_TYPES.merge!(
  ".mpd" => "application/dash+xml",
  ".m3u8" => "application/vnd.apple.mpegurl",
  ".ts" => "video/mp2t",
  ".m4s" => "video/iso.segment"
)
