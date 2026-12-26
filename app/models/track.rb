class Track < ApplicationRecord
  # Validations
  validates :title, presence: true
  # The path is kept byte for byte as the file system reports it, because it
  # is what the file is opened with. On Linux a file name is any sequence of
  # bytes and need not be valid UTF-8 (names written by older systems are
  # often ISO-8859-1). The stock validators call blank? on the value, which
  # raises for such a string, so the path has its own checks.
  validate :path_must_be_present_and_unique
  # The slug names the track's directory under the DASH directory and is part
  # of its public URL, so it must never contain path separators or dots.
  validates :slug, presence: true, uniqueness: true,
                   format: { with: /\A[a-zA-Z0-9-]+\z/ }

  # A track that is removed takes its converted files and its status with it.
  # This happens once the removal is committed: until then a conversion that
  # is about to finish still finds the track, and would publish files after
  # they had been deleted here.
  after_destroy_commit :remove_dash_output

  # Added to the ffmpeg time limit before a "processing" conversion is
  # considered lost (time for the job to start, publish the result and report).
  STALE_PROCESSING_MARGIN = 10.minutes

  # How long a conversion may stay in "processing" before it is considered
  # lost. ffmpeg is killed at its time limit, so a conversion that is still
  # running can never be older than that limit plus a margin.
  #
  # The clock starts when the conversion is requested and starts again when
  # the job begins to run (see DashConverterService#convert_to_dash). A job
  # that waits in the queue for longer than this is therefore taken for lost
  # as well, and may be queued a second time.
  def self.stale_processing_after
    Rails.configuration.dash_config.ffmpeg_timeout.seconds + STALE_PROCESSING_MARGIN
  end

  # Where the file with this stored path is. A music directory given as a
  # relative path makes the stored paths relative too. They are relative to
  # the application directory, which is the working directory of the
  # documented start commands; a process started from somewhere else (a
  # worker, a console) must not look for the files there, and take them for
  # deleted.
  def self.absolute_path(path)
    path = path.to_s
    path.start_with?("/") ? path : File.join(Rails.root.to_s, path)
  end

  # Where the track's audio file is (see Track.absolute_path)
  def file_path
    self.class.absolute_path(path)
  end

  # Generates an ID from the file path
  def self.create_id_from_path(path)
    # Replace non-alphanumeric characters with - (as well as bytes that are
    # not valid UTF-8, which gsub would raise on)
    File.basename(path).scrub("-").gsub(/[^a-zA-Z0-9]/, "-")
  end

  # Generates a slug for the file that no other track is using. Files with the
  # same name in different directories (or names that only differ in
  # punctuation) would otherwise collide and all but the first be dropped.
  #
  # The slug of such a file ends in the first eight hex digits of its path's
  # digest. Two paths can share those, so the digits are extended until the
  # slug is free: a slug that another track has is never handed out.
  def self.unique_slug_for(path)
    slug = create_id_from_path(path)
    return slug unless slug_of_another_track?(slug, path)

    digest = Digest::SHA256.hexdigest(path)
    (8..digest.length).each do |digits|
      candidate = "#{slug}-#{digest[0, digits]}"
      return candidate unless slug_of_another_track?(candidate, path)
    end

    # Not reached unless two paths have the same SHA-256 digest; saving the
    # track then fails on the slug that is taken.
    "#{slug}-#{digest}"
  end

  def self.slug_of_another_track?(slug, path)
    where(slug: slug).where.not(path: path).exists?
  end
  private_class_method :slug_of_another_track?

  # Checks if the track has a DASH manifest available
  def dash_ready?
    dash_path = Rails.root.join(Rails.configuration.dash_config.dash_dir, slug, "manifest.mpd")
    File.exist?(dash_path)
  end

  # Returns the URL for the DASH manifest
  def dash_url
    return nil unless dash_ready?
    "/dash/#{slug}/manifest.mpd"
  end

  # Gets the conversion status for DASH
  def dash_status
    status = Rails.cache.read("dash_status:#{id}")
    return { status: "ready", url: dash_url } if dash_ready?
    # A cached "ready" outlives the files when the DASH directory is emptied;
    # without a manifest there is nothing to play, so the track starts over.
    return { status: "not_started" } if status.nil? || status[:status] == "ready"
    status
  end

  # Sets the conversion status for DASH. A "processing" status records when it
  # started so that conversions which never finish can be detected.
  def set_dash_status(status_hash)
    if status_hash[:status] == "processing" && !status_hash.key?(:started_at)
      status_hash = status_hash.merge(started_at: Time.current.iso8601)
    end

    Rails.cache.write("dash_status:#{id}", status_hash)
  end

  # Forgets the conversion status (a ready track still reports "ready")
  def clear_dash_status
    Rails.cache.delete("dash_status:#{id}")
  end

  # True while a conversion is marked as running and has not been running for
  # longer than stale_processing_after (a crashed or lost job never clears the
  # status, and must not block new conversion requests forever).
  def dash_processing?
    status = dash_status
    return false unless status[:status] == "processing"

    started_at = Time.zone.iso8601(status[:started_at].to_s)
    started_at > self.class.stale_processing_after.ago
  rescue ArgumentError
    false
  end

  # Marks the track as being converted, unless a conversion is already
  # running. Returns true if the caller made the claim and so is the one that
  # must queue the conversion.
  #
  # Checking the status and then setting it is not atomic, so the two steps
  # are guarded by a lock entry that only one caller can create (unless_exist
  # is atomic in Solid Cache and in the memory store). A caller that does not
  # get the lock loses to the one that is claiming the track at that moment.
  # The lock expires on its own in case its holder dies before releasing it.
  def claim_dash_conversion
    lock_key = "dash_claim:#{id}"
    return false unless Rails.cache.write(lock_key, true, unless_exist: true, expires_in: 1.minute)

    begin
      return false if dash_processing?

      set_dash_status(status: "processing")
      true
    ensure
      Rails.cache.delete(lock_key)
    end
  end

  # Runs the block unless a conversion of this track is running right now, in
  # this or any other worker. Returns false when the block was not run.
  #
  # The status alone cannot keep two jobs for one track apart: a job that
  # waited in the queue for longer than stale_processing_after has been
  # queued a second time. The job that runs therefore holds a lock entry that
  # only one can create. It expires on its own, in case the worker is killed,
  # after the longest a conversion can take.
  def with_dash_conversion_lock
    lock_key = "dash_running:#{id}"
    token = SecureRandom.hex(8)
    return false unless Rails.cache.write(lock_key, token, unless_exist: true,
                                          expires_in: self.class.stale_processing_after)

    begin
      yield
      true
    ensure
      # Not a lock that expired meanwhile and now belongs to another job
      Rails.cache.delete(lock_key) if Rails.cache.read(lock_key) == token
    end
  end

  # True when a conversion is marked as running but is too old to be alive.
  def dash_processing_stale?
    dash_status[:status] == "processing" && !dash_processing?
  end

  # Scans the music directory and loads all tracks
  def self.scan_music_directory
    config = Rails.configuration.dash_config
    music_dir = config.music_dir.to_s
    allowed_exts = config.allowed_exts

    tracks_count = 0
    audio_files = 0
    Dir.glob("**/*", base: absolute_path(music_dir)).sort.each do |relative_path|
      # Stored as it was found: under the music directory as it was given
      path = File.join(music_dir, relative_path)

      begin
        next unless File.file?(absolute_path(path))

        # An extension that is not valid UTF-8 makes downcase raise; that
        # must only skip this file, not end the scan.
        ext = File.extname(path).downcase
        next unless allowed_exts.include?(ext)

        audio_files += 1

        track = import_file(path)

        if track.persisted?
          tracks_count += 1
        else
          Rails.logger.error("Could not save track: #{track.errors.full_messages.join(', ')}")
        end
      rescue => e
        Rails.logger.error("Error processing file #{path}: #{e.message}")
        Rails.logger.error(e.backtrace.join("\n"))
      end
    end

    if audio_files.zero?
      # An empty library is far more often a disk that is not mounted than a
      # collection that was deleted on purpose; dropping every track and its
      # converted files for that would be costly to undo.
      Rails.logger.warn("No audio files found in #{music_dir}; not removing any tracks") if exists?
    else
      remove_missing_tracks
    end

    tracks_count
  end

  # Removes the tracks whose file is no longer on disk (wherever it was),
  # along with their converted files. Returns how many were removed.
  def self.remove_missing_tracks
    removed = 0

    find_each do |track|
      next unless file_gone?(track.file_path)

      Rails.logger.info("Removing track #{track.id} (#{track.title}): its file is gone")
      track.destroy
      removed += 1
    rescue => e
      Rails.logger.error("Could not remove track #{track.id}: #{e.message}")
    end

    removed
  end

  # True only when the file system says for certain that the file was deleted.
  # Removing a track also deletes its converted files, so every case in which
  # the file may merely be out of reach keeps the track:
  #
  # - any error other than "no such file" (permission denied on a directory,
  #   an I/O error, a stale network mount, a symbolic link loop);
  # - a symbolic link on the way to the file whose target is not there;
  # - a directory on the way to the file that is now completely empty, which
  #   is what the mount point of a disk that is not mounted looks like.
  #
  # A directory that has the file's name counts as a deleted file when it is
  # certain that it took the file's place (see replaced_by_directory?).
  def self.file_gone?(path)
    begin
      return replaced_by_directory?(path) if File.stat(path).directory?

      return false
    rescue Errno::ENOENT, Errno::ENOTDIR
      # Not there: find out below whether that can be trusted.
    end

    # What is left of the way to the file: the file's own name when it is a
    # link that leads nowhere, otherwise the closest directory (or link, or
    # file) above it that exists.
    remainder = closest_existing_entry(path)
    if remainder == path
      Rails.logger.warn("Keeping the track for #{path}: it is a link whose target is not there")
      return false
    end

    # stat follows a link, and fails when it leads nowhere. Listing fails for
    # a directory that cannot be read.
    return true unless File.stat(remainder).directory? && Dir.children(remainder).empty?

    Rails.logger.warn("Keeping the track for #{path}: #{remainder} is empty, as if a disk were not mounted")
    false
  rescue SystemCallError => e
    Rails.logger.warn("Keeping the track for #{path}: cannot tell whether its file was deleted (#{e.message})")
    false
  end
  private_class_method :file_gone?

  # True when the directory at +path+, where a track's file was, shows that
  # the file was deleted: the directory is really there (not behind a link,
  # which may lead to another disk) and has something in it. An empty one may
  # be the mount point of something that is not mounted, and is left alone.
  def self.replaced_by_directory?(path)
    return true if File.lstat(path).directory? && !Dir.children(path).empty?

    Rails.logger.warn("Keeping the track for #{path}: an empty directory or a link to a directory has its name")
    false
  end
  private_class_method :replaced_by_directory?

  # +path+ itself if something by that name exists (lstat does not follow a
  # link), otherwise the closest entry on the way to it that does.
  def self.closest_existing_entry(path)
    loop do
      begin
        File.lstat(path)
        return path
      rescue Errno::ENOENT, Errno::ENOTDIR
        # Keep going up
      end

      parent = File.dirname(path)
      return parent if parent == path

      path = parent
    end
  end
  private_class_method :closest_existing_entry

  # Creates the track for an audio file, or brings the metadata of the track
  # it already has up to date with the file's tags.
  def self.import_file(path)
    tags = probe_tags(absolute_path(path))
    # Not find_by: where prepared statements are off (in development, because
    # of the query log tags) it builds the SQL text with the path in it and
    # then calls blank? on that text, which raises for a path that is not
    # valid UTF-8. A relation hands the same query over unexamined.
    track = where(path: path).take

    if track.nil?
      Rails.logger.info("Adding track: #{path}")
      slug = unique_slug_for(path)
      discard_unowned_dash_output(slug)
      create(track_info(path, tags || {}).merge(path: path, slug: slug))
    else
      # Without readable tags there is nothing better than what is stored;
      # a file that ffprobe fails on once must not lose its metadata. The
      # slug never changes: it names the converted files.
      track.update(track_info(path, tags)) if tags
      track
    end
  end
  private_class_method :import_file

  # Deletes converted files found under a slug that no track has. They were
  # left by a track that was removed without its files being deleted (the
  # process was killed first, or the database was replaced) and belong to
  # another file; a new track given that slug would otherwise count as
  # converted and play them.
  def self.discard_unowned_dash_output(slug)
    dir = dash_output_dir(slug)
    return unless dir && File.exist?(dir)
    # Never the files of a track that exists, whatever led to its slug
    # being chosen for another file.
    return if exists?(slug: slug)

    Rails.logger.warn("Removing converted files left in #{dir} by a track that no longer exists")
    FileUtils.rm_rf(dir)
  end
  private_class_method :discard_unowned_dash_output

  # The directory the converted files of the track with this slug are in.
  # The slug becomes a directory name; one that does not look like a slug
  # (nil here) must never be turned into a path that is deleted.
  def self.dash_output_dir(slug)
    return nil unless slug.to_s.match?(/\A[a-zA-Z0-9-]+\z/)

    Rails.root.join(Rails.configuration.dash_config.dash_dir, slug)
  end

  # The metadata of an audio file: its tags, or the file name and "Unknown"
  # where it has none.
  def self.track_info(file_path, tags)
    {
      title: tags["title"].presence || display_name(File.basename(file_path, ".*")),
      artist: tags["artist"].presence || "Unknown",
      album: tags["album"].presence || "Unknown",
      format: File.extname(file_path).delete(".").downcase
    }
  end
  private_class_method :track_info

  # A file name as valid UTF-8, for display. A name that is not UTF-8 is read
  # as Windows-1252, which covers ISO-8859-1 file names; the few bytes that
  # mean nothing there become replacement characters.
  def self.display_name(name)
    name = name.dup.force_encoding(Encoding::UTF_8)
    return name if name.valid_encoding?

    name.force_encoding(Encoding::Windows_1252).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
  end
  private_class_method :display_name

  # Returns the container-level tags of the file with lower-cased keys
  # (FLAC and Ogg report them as TITLE, ARTIST, ...): {} for a file without
  # tags, nil when ffprobe is missing, fails or takes too long.
  def self.probe_tags(file_path)
    # No shell is involved: the path is passed as a single argument, and "--"
    # keeps a file name starting with "-" from being read as an option.
    # ffprobe can hang on a damaged file or an unresponsive mount; the time
    # limit keeps one such file from blocking the whole scan.
    config = Rails.configuration.dash_config
    output, _stderr, status = BoundedCommand.capture(
      config.ffprobe_path.to_s,
      "-v", "quiet",
      "-print_format", "json",
      "-show_format",
      "--", file_path,
      timeout: config.ffprobe_timeout
    )
    return nil unless status.success?

    tags = JSON.parse(output).dig("format", "tags")
    tags.is_a?(Hash) ? tags.transform_keys(&:downcase) : {}
  rescue JSON::ParserError, SystemCallError, BoundedCommand::TimedOut => e
    Rails.logger.warn("Could not read metadata from #{file_path}: #{e.message}")
    nil
  end
  private_class_method :probe_tags

  private

  def path_must_be_present_and_unique
    if path.to_s.b.strip.empty?
      errors.add(:path, :blank)
    elsif Track.where(path: path).where.not(id: id).exists?
      errors.add(:path, :taken)
    end
  end

  def remove_dash_output
    dir = self.class.dash_output_dir(slug)
    FileUtils.rm_rf(dir) if dir
    clear_dash_status
  end
end
