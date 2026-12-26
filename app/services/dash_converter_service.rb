class DashConverterService
  attr_reader :track, :output_dir, :manifest_path, :config

  # Scratch directories are named "<slug>.tmp-<8 hex digits>". A slug never
  # contains a dot, so the pattern cannot match a converted track.
  WORK_DIR_PATTERN = /\A[a-zA-Z0-9-]+\.tmp-\h{8}\z/

  # A scratch directory is abandoned once it has been left untouched for this
  # much longer than a conversion can take (the ffmpeg time limit).
  STALE_WORK_DIR_MARGIN = 1.hour

  # Removes the scratch directories of conversions whose worker was killed
  # before it could clean up. A directory that a running conversion may still
  # be using is never old enough to be removed.
  def self.remove_stale_work_dirs
    config = Rails.configuration.dash_config
    dash_dir = Rails.root.join(config.dash_dir).to_s
    cutoff = Time.current - config.ffmpeg_timeout - STALE_WORK_DIR_MARGIN

    Dir.children(dash_dir).grep(WORK_DIR_PATTERN).each do |name|
      path = File.join(dash_dir, name)
      stat = File.lstat(path)
      next unless stat.directory? && stat.mtime < cutoff

      Rails.logger.info("Removing abandoned conversion directory #{path}")
      FileUtils.rm_rf(path)
    end
  rescue SystemCallError => e
    Rails.logger.warn("Could not clean up abandoned conversion directories: #{e.message}")
  end

  def initialize(track)
    @track = track
    @config = Rails.configuration.dash_config
    @output_dir = Rails.root.join(@config.dash_dir, track.slug)
    @manifest_path = File.join(@output_dir, "manifest.mpd")
  end

  def convert_to_dash
    track.set_dash_status(status: "processing")
    self.class.remove_stale_work_dirs

    # ffmpeg writes a first manifest long before it has finished, and a track
    # counts as ready as soon as its manifest exists. The conversion therefore
    # runs in a scratch directory that is moved into place only when it is
    # complete, so an unfinished or failed conversion is never served.
    work_dir = "#{output_dir}.tmp-#{SecureRandom.hex(4)}"
    work_manifest = File.join(work_dir, "manifest.mpd")

    cmd = [
      config.ffmpeg_path,
      "-y",                                    # Overwrite existing files
      "-i", "file:#{track.path}",              # Input file (never an option or URL)
      "-map", "0:a",                           # Select only audio stream
      "-c:a", "libopus",
      "-b:a", "80k",                          # Reasonable bitrate
      "-vn",                                   # Exclude video streams (including album cover)
      "-f", "dash",                            # DASH format
      "-dash_segment_type", "mp4",             # Explicit segment type
      "-single_file", "1",                     # Generate a single file for representations
      "-single_file_name", "stream.m4s",       # Single file name
      "-init_seg_name", "init.mp4",            # Standard name for init segment
      "-media_seg_name", "chunk-$Number$.m4s", # Standard name for media segments
      "-seg_duration", "4",                    # Larger segments for fewer interruptions
      "-use_template", "1",                    # Use templates
      "-use_timeline", "0",                    # Don't use timeline (simplifies format)
      "-window_size", "0",                     # Set window size to 0 (all segments)
      work_manifest                            # Path for manifest
    ]

    Rails.logger.info("Generating DASH manifest for track #{track.title}")
    Rails.logger.info("Using command: #{cmd.join(' ')}")

    begin
      FileUtils.mkdir_p(work_dir)

      # A conversion that hangs would otherwise occupy a worker forever.
      _stdout, stderr, status = BoundedCommand.capture(*cmd, timeout: config.ffmpeg_timeout)

      unless status.success?
        # ffmpeg's output contains file system paths, so it goes to the log
        # only; the status is readable by any API client.
        Rails.logger.error("Error creating DASH manifest: #{stderr}")
        track.set_dash_status(status: "error", error: "Error creating DASH manifest (ffmpeg exited with status #{status.exitstatus})")
        return false
      end

      fix_manifest_for_compatibility(work_manifest)

      # A rescan may have removed the track while ffmpeg was running; its
      # output must not be published with no track left to own it.
      unless Track.exists?(track.id)
        Rails.logger.info("Track #{track.title} was removed during its conversion; discarding the result")
        track.clear_dash_status
        return true
      end

      publish(work_dir)

      # Checking for the track and publishing are two steps, and a rescan can
      # remove the track between them. Its files are deleted once the removal
      # is committed (Track#remove_dash_output); what is published after that
      # is taken back here.
      unless Track.exists?(track.id)
        Rails.logger.info("Track #{track.title} was removed while its conversion was published; discarding the result")
        FileUtils.rm_rf(output_dir)
        track.clear_dash_status
        return true
      end

      track.set_dash_status(status: "ready", url: "/dash/#{track.slug}/manifest.mpd")
      Rails.logger.info("Track #{track.title} has been successfully converted to VLC-compatible DASH format")

      true
    rescue BoundedCommand::TimedOut => e
      Rails.logger.error("Error creating DASH manifest: #{e.message}")
      track.set_dash_status(status: "error", error: "Error creating DASH manifest (ffmpeg timed out)")
      false
    rescue => e
      Rails.logger.error("Error processing DASH: #{e.message}")
      Rails.logger.error(e.backtrace.join("\n"))
      track.set_dash_status(status: "error", error: "Error creating DASH manifest (#{e.class.name})")
      false
    ensure
      FileUtils.rm_rf(work_dir)
    end
  end

  # Puts a finished conversion in the place it is served from.
  def publish(work_dir)
    FileUtils.rm_rf(output_dir)
    File.rename(work_dir, output_dir)
  end

  def fix_manifest_for_compatibility(manifest_path = self.manifest_path)
    return unless File.exist?(manifest_path)

    begin
      content = File.read(manifest_path)

      unless content.include?('minBufferTime="PT')
        content.sub!('<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"',
                    '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" minBufferTime="PT4S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011"')
      end

      unless content.include?('mimeType="audio/mp4"')
        content.gsub!("<AdaptationSet",
                     '<AdaptationSet mimeType="audio/mp4" contentType="audio" subsegmentAlignment="true"')
      end

      unless content.include?('codecs="opus"')
        content.gsub!("<Representation",
                     '<Representation codecs="opus"')
      end

      content.gsub!(/<SegmentTemplate.*?>(.*?)<\/SegmentTemplate>/m) do |match|
        '<SegmentTemplate initialization="init.mp4" media="chunk-$Number$.m4s" startNumber="1" timescale="1000" duration="4000"/>'
      end

      File.write(manifest_path, content)
    rescue => e
      Rails.logger.error("Error in fix_manifest_for_compatibility: #{e.message}")
    end
  end
end
