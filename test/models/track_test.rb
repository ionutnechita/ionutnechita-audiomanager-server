require "test_helper"

class TrackTest < ActiveSupport::TestCase
  include DashDirectories

  class SlowReadStore < ActiveSupport::Cache::MemoryStore
    def read(...) = super.tap { sleep 0.05 }
  end

  # Creates a music file whose name is not valid UTF-8. Linux file systems
  # take any bytes; where the file system refuses, the test is skipped.
  def write_latin1_music_file(name)
    write_music_file(name)
  rescue Errno::EILSEQ, Errno::EINVAL
    skip "this file system does not accept file names that are not valid UTF-8"
  end

  def build_track(**attributes)
    Track.new({ title: "Song", path: "/music/song.mp3", slug: "song-mp3" }.merge(attributes))
  end

  # Installs a fake ffprobe that prints +output+ and records its arguments,
  # one per line, so tests can check how the file path was passed.
  def stub_ffprobe(output, exit_status: 0)
    @ffprobe_args = File.join(@tmp_root, "ffprobe-args")
    Rails.configuration.dash_config.ffprobe_path = write_script("ffprobe", <<~SH)
      printf '%s\\n' "$@" > '#{@ffprobe_args}'
      cat <<'JSON'
      #{output}
      JSON
      exit #{exit_status}
    SH
  end

  test "is valid with a title, path and slug" do
    assert build_track.valid?
  end

  test "requires a title, a path and a slug" do
    track = Track.new

    assert_not track.valid?
    assert_includes track.errors[:title], "can't be blank"
    assert_includes track.errors[:path], "can't be blank"
    assert_includes track.errors[:slug], "can't be blank"
  end

  test "requires a unique path and slug" do
    build_track.save!

    assert_includes build_track(slug: "other").tap(&:valid?).errors[:path], "has already been taken"
    assert_includes build_track(path: "/music/other.mp3").tap(&:valid?).errors[:slug], "has already been taken"
  end

  test "rejects slugs that could escape the DASH directory" do
    [ "../etc", "a/b", "a.b", "a b", "song\n" ].each do |slug|
      assert_not build_track(slug: slug).valid?, "expected #{slug.inspect} to be invalid"
    end
  end

  test "create_id_from_path keeps only letters, digits and dashes of the file name" do
    assert_equal "My-Song--live--mp3", Track.create_id_from_path("/music/a b/My Song (live).mp3")
  end

  test "unique_slug_for disambiguates files that share a file name" do
    build_track(path: "/music/a/song.mp3").save!

    assert_equal "song-mp3", Track.unique_slug_for("/music/a/song.mp3")
    slug = Track.unique_slug_for("/music/b/song.mp3")
    assert_match(/\Asong-mp3-[0-9a-f]{8}\z/, slug)
    assert_equal slug, Track.unique_slug_for("/music/b/song.mp3")
  end

  # Two paths with the same file name whose SHA-256 digests begin with the
  # same eight hex digits. Found by trying, which takes a fraction of a second.
  def paths_with_colliding_digests(directory)
    seen = {}
    (0..).each do |number|
      path = File.join(directory, "n#{number}", "song.mp3")
      prefix = Digest::SHA256.hexdigest(path)[0, 8]
      return [ seen[prefix], path ] if seen.key?(prefix)

      seen[prefix] = path
    end
  end

  test "unique_slug_for gives every file its own slug when the short digests of two paths are the same" do
    first, second = paths_with_colliding_digests("/music")
    build_track(path: "/music/song.mp3").save!
    first_slug = Track.unique_slug_for(first)
    build_track(path: first, slug: first_slug).save!

    second_slug = Track.unique_slug_for(second)

    assert_match(/\Asong-mp3-[0-9a-f]{8}\z/, first_slug)
    assert_match(/\Asong-mp3-[0-9a-f]{9,}\z/, second_slug)
    assert second_slug.start_with?(first_slug)
    assert build_track(path: second, slug: second_slug).save
  end

  test "scan_music_directory leaves the converted files of a track alone when another file is given its slug" do
    stub_ffprobe("{}", exit_status: 1)
    first, second = paths_with_colliding_digests(@music_dir)
    # Scanned first, so this one gets the plain slug and the others a digest
    write_music_file("a/song.mp3")
    File.write(first.tap { |path| FileUtils.mkdir_p(File.dirname(path)) }, "not really audio")
    Track.scan_music_directory
    converted = Track.find_by!(path: first)
    write_dash_file("#{converted.slug}/manifest.mpd", "<MPD/>")

    File.write(second.tap { |path| FileUtils.mkdir_p(File.dirname(path)) }, "not really audio")
    Track.scan_music_directory

    assert converted.dash_ready?, "the converted files of a track that still exists were deleted"
    assert_equal 3, Track.distinct.count(:slug)
  end

  test "dash_ready? and dash_url depend on the manifest being on disk" do
    track = build_track

    assert_not track.dash_ready?
    assert_nil track.dash_url
    assert_equal({ status: "not_started" }, track.dash_status)

    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

    assert track.dash_ready?
    assert_equal "/dash/song-mp3/manifest.mpd", track.dash_url
    assert_equal({ status: "ready", url: "/dash/song-mp3/manifest.mpd" }, track.dash_status)
  end

  test "dash_status does not report ready once the manifest has been deleted" do
    track = build_track.tap(&:save!)
    manifest = write_dash_file("song-mp3/manifest.mpd", "<MPD/>")
    track.set_dash_status(status: "ready", url: "/dash/song-mp3/manifest.mpd")

    File.delete(manifest)

    assert_nil track.dash_url
    assert_equal({ status: "not_started" }, track.dash_status)
    assert track.claim_dash_conversion
  end

  test "a conversion is not taken for lost while ffmpeg may still be running" do
    track = build_track.tap(&:save!)
    track.set_dash_status(status: "processing")

    # The default ffmpeg time limit is one hour.
    travel_to 59.minutes.from_now do
      assert track.dash_processing?
      assert_not track.dash_processing_stale?
      assert_not track.claim_dash_conversion
    end
  end

  test "the time after which a conversion is lost follows the ffmpeg time limit" do
    track = build_track.tap(&:save!)
    Rails.configuration.dash_config.ffmpeg_timeout = 3.hours.to_i
    track.set_dash_status(status: "processing")

    travel_to 3.hours.from_now do
      assert track.dash_processing?
    end
    travel_to (3.hours + 11.minutes).from_now do
      assert track.dash_processing_stale?
    end
  end

  test "a processing status is only current for a limited time" do
    track = build_track.tap(&:save!)

    track.set_dash_status(status: "processing")
    assert track.dash_processing?
    assert_not track.dash_processing_stale?

    travel_to 71.minutes.from_now do
      assert_not track.dash_processing?
      assert track.dash_processing_stale?
    end

    track.set_dash_status(status: "error", error: "boom")
    assert_not track.dash_processing?
    assert_not track.dash_processing_stale?
  end

  test "claim_dash_conversion succeeds unless a conversion is running" do
    track = build_track.tap(&:save!)

    assert track.claim_dash_conversion
    assert track.dash_processing?
    assert_not track.claim_dash_conversion

    track.set_dash_status(status: "error", error: "boom")
    assert track.claim_dash_conversion

    travel_to 71.minutes.from_now do
      assert track.claim_dash_conversion, "a stale conversion must not block a new one"
      assert track.dash_processing?
    end
  end

  test "only one of several simultaneous claims for a conversion succeeds" do
    # Slow reads keep every thread between checking the status and setting it
    # at the same time.
    Rails.cache = SlowReadStore.new
    track = build_track.tap(&:save!)

    claims = Array.new(5) { Thread.new { track.claim_dash_conversion } }.map(&:value)

    assert_equal 1, claims.count(true)
    assert track.dash_processing?
    assert_not track.claim_dash_conversion
  end

  test "scan_music_directory imports audio files and skips everything else" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("album/one.mp3")
    write_music_file("album/two.FLAC")
    write_music_file("album/cover.jpg")
    write_music_file("notes.txt")

    assert_equal 2, Track.scan_music_directory

    assert_equal [ "one", "two" ], Track.order(:title).pluck(:title)
    two = Track.find_by!(title: "two")
    assert_equal File.join(@music_dir, "album/two.FLAC"), two.path
    assert_equal "flac", two.format
    assert_equal "Unknown", two.artist
    assert_equal "Unknown", two.album
    assert_equal "two-FLAC", two.slug
  end

  test "scan_music_directory is idempotent" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one.mp3")

    assert_equal 1, Track.scan_music_directory
    assert_no_difference -> { Track.count } do
      assert_equal 1, Track.scan_music_directory
    end
  end

  test "scan_music_directory removes tracks whose file is gone, with their DASH files and status" do
    stub_ffprobe("{}", exit_status: 1)
    gone = write_music_file("gone.mp3")
    write_music_file("kept.mp3")
    Track.scan_music_directory
    gone_track = Track.find_by!(path: gone)
    kept_track = Track.find_by!(title: "kept")
    write_dash_file("gone-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("gone-mp3/stream.m4s", "data")
    write_dash_file("kept-mp3/manifest.mpd", "<MPD/>")
    gone_track.set_dash_status(status: "ready", url: "/dash/gone-mp3/manifest.mpd")

    File.delete(gone)

    assert_equal 1, Track.scan_music_directory
    assert_equal [ kept_track ], Track.all.to_a
    assert_not Dir.exist?(File.join(@dash_dir, "gone-mp3"))
    assert_nil Rails.cache.read("dash_status:#{gone_track.id}")
    assert kept_track.dash_ready?
  end

  test "scan_music_directory does not give a new track the converted files left under its slug" do
    stub_ffprobe("{}", exit_status: 1)
    # Left behind by a track that was removed without its files being
    # deleted (the process died first), or by an earlier database.
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("song-mp3/stream.m4s", "another song")
    write_music_file("song.mp3")

    Track.scan_music_directory

    track = Track.sole
    assert_equal "song-mp3", track.slug
    assert_not track.dash_ready?
    assert_equal({ status: "not_started" }, track.dash_status)
    assert_not Dir.exist?(File.join(@dash_dir, "song-mp3"))
  end

  test "scan_music_directory leaves the converted files of a known track alone" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("song.mp3")
    Track.scan_music_directory
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

    Track.scan_music_directory

    assert Track.sole.dash_ready?
  end

  test "a relative music directory is looked up in the application, whatever the working directory" do
    stub_ffprobe("{}", exit_status: 1)
    relative = Pathname.new(@music_dir).relative_path_from(Rails.root).to_s
    Rails.configuration.dash_config.music_dir = relative
    write_music_file("one/a.mp3")
    deleted = write_music_file("one/b.mp3")

    # From the application directory, as the documented commands run
    Dir.chdir(Rails.root) { assert_equal 2, Track.scan_music_directory }
    # The paths are stored as before: under the directory as it was given
    assert_equal [ "#{relative}/one/a.mp3", "#{relative}/one/b.mp3" ], Track.order(:path).pluck(:path)
    # ... while the file itself is always addressed in full
    probed = File.read(@ffprobe_args).lines(chomp: true).last
    assert probed.start_with?("/"), "ffprobe was given the relative path #{probed}"
    assert_equal deleted, File.expand_path(probed)

    File.delete(deleted)
    Dir.chdir(@tmp_root) { assert_equal 1, Track.scan_music_directory }

    assert_equal [ "#{relative}/one/a.mp3" ], Track.pluck(:path)
  end

  test "scan_music_directory keeps every track when the library looks empty" do
    stub_ffprobe("{}", exit_status: 1)
    path = write_music_file("one.mp3")
    Track.scan_music_directory
    write_dash_file("one-mp3/manifest.mpd", "<MPD/>")

    # What an unmounted disk looks like: the directory is there, the files are not.
    File.delete(path)

    assert_equal 0, Track.scan_music_directory
    assert_equal 1, Track.count
    assert Track.sole.dash_ready?
  end

  # Scans a library of two albums and gives every track converted files.
  def scan_two_albums
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one/a.mp3")
    write_music_file("two/b.mp3")
    Track.scan_music_directory
    write_dash_file("a-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("b-mp3/manifest.mpd", "<MPD/>")
  end

  def assert_both_albums_kept
    assert_equal %w[a b], Track.order(:title).pluck(:title)
    assert Track.all.all?(&:dash_ready?), "the converted files of a kept track were deleted"
  end

  test "scan_music_directory keeps the tracks of a directory it is not allowed to enter" do
    skip "root is allowed to enter every directory" if Process.uid.zero?
    scan_two_albums

    File.chmod(0o000, File.join(@music_dir, "two"))
    begin
      assert_equal 1, Track.scan_music_directory
    ensure
      File.chmod(0o755, File.join(@music_dir, "two"))
    end

    assert_both_albums_kept
  end

  test "scan_music_directory keeps the tracks of a directory that cannot be resolved" do
    scan_two_albums

    # A link to itself: every path through it fails, but not with "no such file".
    FileUtils.mv(File.join(@music_dir, "two"), File.join(@tmp_root, "two"))
    File.symlink("two", File.join(@music_dir, "two"))

    Track.scan_music_directory

    assert_both_albums_kept
  end

  test "scan_music_directory keeps the tracks behind a link whose target is not there" do
    scan_two_albums

    FileUtils.mv(File.join(@music_dir, "two"), File.join(@tmp_root, "two"))
    File.symlink(File.join(@tmp_root, "unmounted"), File.join(@music_dir, "two"))

    Track.scan_music_directory

    assert_both_albums_kept
  end

  test "scan_music_directory keeps a track whose file is a link to a target that is not there" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one/a.mp3")
    target = write_file(@tmp_root, "other-disk/b.mp3", "not really audio")
    File.symlink(target, File.join(@music_dir, "one", "b.mp3"))
    Track.scan_music_directory
    write_dash_file("a-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("b-mp3/manifest.mpd", "<MPD/>")

    # The disk the link points into is not mounted.
    FileUtils.rm_rf(File.join(@tmp_root, "other-disk"))

    Track.scan_music_directory

    assert_both_albums_kept
  end

  test "scan_music_directory keeps the tracks of a directory that is now empty" do
    scan_two_albums

    # What a disk mounted inside the library looks like when it is not mounted.
    FileUtils.rm_rf(File.join(@music_dir, "two"))
    Dir.mkdir(File.join(@music_dir, "two"))

    Track.scan_music_directory

    assert_both_albums_kept
  end

  test "scan_music_directory keeps the tracks whose directory is gone when what is left of the way there is empty" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one/a.mp3")
    write_music_file("disk/album/b.mp3")
    Track.scan_music_directory

    FileUtils.rm_rf(File.join(@music_dir, "disk"))
    Dir.mkdir(File.join(@music_dir, "disk"))

    Track.scan_music_directory

    assert_equal %w[a b], Track.order(:title).pluck(:title)
  end

  test "scan_music_directory removes the tracks of a directory that was deleted" do
    scan_two_albums

    FileUtils.rm_rf(File.join(@music_dir, "two"))

    Track.scan_music_directory

    assert_equal %w[a], Track.pluck(:title)
    assert_not Dir.exist?(File.join(@dash_dir, "b-mp3"))
  end

  test "scan_music_directory keeps a track whose file is a link when the way to its target is cut" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one/a.mp3")
    target = write_file(@tmp_root, "other-disk/album/b.mp3", "not really audio")
    # Two links in a row lead to the file
    File.symlink(target, File.join(@tmp_root, "shortcut.mp3"))
    File.symlink(File.join(@tmp_root, "shortcut.mp3"), File.join(@music_dir, "one", "b.mp3"))
    Track.scan_music_directory
    write_dash_file("a-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("b-mp3/manifest.mpd", "<MPD/>")
    other_disk = File.join(@tmp_root, "other-disk")

    # The disk is not mounted: its mount point is an empty directory.
    FileUtils.mv(other_disk, File.join(@tmp_root, "elsewhere"))
    Dir.mkdir(other_disk)
    Track.scan_music_directory
    assert_both_albums_kept

    # Something that is not a directory is in the way.
    Dir.rmdir(other_disk)
    File.write(other_disk, "")
    Track.scan_music_directory
    assert_both_albums_kept

    # The second link is gone as well.
    File.delete(File.join(@tmp_root, "shortcut.mp3"))
    Track.scan_music_directory
    assert_both_albums_kept
  end

  test "scan_music_directory keeps a track whose file is a link into a directory it is not allowed to enter" do
    skip "root is allowed to enter every directory" if Process.uid.zero?
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("one/a.mp3")
    target = write_file(@tmp_root, "other-disk/b.mp3", "not really audio")
    File.symlink(target, File.join(@music_dir, "one", "b.mp3"))
    Track.scan_music_directory
    write_dash_file("a-mp3/manifest.mpd", "<MPD/>")
    write_dash_file("b-mp3/manifest.mpd", "<MPD/>")

    File.chmod(0o000, File.join(@tmp_root, "other-disk"))
    begin
      Track.scan_music_directory
    ensure
      File.chmod(0o755, File.join(@tmp_root, "other-disk"))
    end

    assert_both_albums_kept
  end

  test "scan_music_directory removes a track whose file was replaced by a directory with something in it" do
    scan_two_albums

    File.delete(File.join(@music_dir, "two", "b.mp3"))
    write_music_file("two/b.mp3/part-1.mp3")

    Track.scan_music_directory

    assert_equal %w[a part-1], Track.order(:title).pluck(:title)
    assert_not Dir.exist?(File.join(@dash_dir, "b-mp3"))
  end

  test "scan_music_directory keeps a track whose file was replaced by an empty directory" do
    scan_two_albums

    # A mount point is an empty directory while nothing is mounted on it.
    File.delete(File.join(@music_dir, "two", "b.mp3"))
    Dir.mkdir(File.join(@music_dir, "two", "b.mp3"))
    write_music_file("two/c.mp3")

    Track.scan_music_directory

    assert_equal %w[a b c], Track.order(:title).pluck(:title)
    assert Track.find_by(title: "b").dash_ready?
  end

  test "scan_music_directory keeps a track whose file was replaced by a link to a directory" do
    scan_two_albums

    # Where the link leads may be another disk, with other files on it today.
    File.delete(File.join(@music_dir, "two", "b.mp3"))
    write_file(@tmp_root, "other-disk/c.mp3", "not really audio")
    File.symlink(File.join(@tmp_root, "other-disk"), File.join(@music_dir, "two", "b.mp3"))
    write_music_file("two/c.mp3")

    Track.scan_music_directory

    assert_equal %w[a b c], Track.order(:title).pluck(:title)
    assert Track.find_by(title: "b").dash_ready?
  end

  test "scan_music_directory removes the tracks of a directory that was replaced by a file" do
    scan_two_albums

    FileUtils.rm_rf(File.join(@music_dir, "two"))
    write_music_file("two", "now a file")

    Track.scan_music_directory

    assert_equal %w[a], Track.pluck(:title)
  end

  test "destroying a track never deletes outside its own DASH directory" do
    write_dash_file("other-mp3/manifest.mpd", "<MPD/>")
    track = build_track.tap(&:save!)
    track.update_column(:slug, "..")

    track.destroy

    assert Dir.exist?(@dash_dir)
    assert File.exist?(File.join(@dash_dir, "other-mp3/manifest.mpd"))
  end

  test "scan_music_directory refreshes the metadata of tracks whose tags changed" do
    stub_ffprobe('{"format": {"tags": {"title": "Old Title", "artist": "Old Artist", "album": "Old Album"}}}')
    write_music_file("one.mp3")
    Track.scan_music_directory
    track = Track.sole
    write_dash_file("one-mp3/manifest.mpd", "<MPD/>")

    stub_ffprobe('{"format": {"tags": {"title": "New Title", "artist": "New Artist"}}}')

    assert_equal 1, Track.scan_music_directory
    track.reload
    assert_equal [ "New Title", "New Artist", "Unknown" ], [ track.title, track.artist, track.album ]
    assert_equal "one-mp3", track.slug
    assert track.dash_ready?, "the converted files stay with the track"
  end

  test "scan_music_directory keeps the stored metadata when ffprobe fails" do
    stub_ffprobe('{"format": {"tags": {"title": "Real Title", "artist": "Someone"}}}')
    write_music_file("one.mp3")
    Track.scan_music_directory

    [ -> { stub_ffprobe("{}", exit_status: 1) },
      -> { stub_ffprobe("not json") },
      -> { Rails.configuration.dash_config.ffprobe_path = File.join(@tmp_root, "no-such-ffprobe") } ].each do |break_ffprobe|
      break_ffprobe.call

      assert_equal 1, Track.scan_music_directory
      assert_equal [ "Real Title", "Someone" ], Track.sole.then { |track| [ track.title, track.artist ] }
    end
  end

  test "scan_music_directory imports files that share a file name" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("a/song.mp3")
    write_music_file("b/song.mp3")

    assert_equal 2, Track.scan_music_directory
    assert_equal 2, Track.count
    assert_equal 2, Track.distinct.count(:slug)
  end

  test "scan_music_directory imports file names that are not valid UTF-8" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("a.mp3")
    latin1 = write_latin1_music_file("caf\xE9 \x93live\x94.mp3".b)

    assert_equal 2, Track.scan_music_directory

    track = Track.find_by!(slug: "caf---live--mp3")
    assert_equal "café “live”", track.title
    assert track.title.valid_encoding?
    # The path is what the file is opened with, so it keeps the original bytes.
    assert_equal latin1.b, track.path.b
    assert File.exist?(track.path)
    # It was the last file scanned, so the recorded ffprobe call is for it.
    assert_equal latin1.b, File.binread(@ffprobe_args).lines(chomp: true).last
    assert_equal [ "a", "café “live”" ], Track.order(:title).pluck(:title)

    assert_no_difference -> { Track.count } do
      assert_equal 2, Track.scan_music_directory
    end
  end

  test "scan_music_directory imports file names that are not valid UTF-8 without prepared statements" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("ascii.mp3")
    latin1 = write_latin1_music_file("caf\xE9.mp3".b)

    # As in development, where query log tags turn prepared statements off
    # and every value becomes part of the SQL text.
    Track.lease_connection.unprepared_statement do
      assert_equal 2, Track.scan_music_directory
      assert_equal 2, Track.scan_music_directory
    end

    assert_equal [ "ascii", "caf\u00E9" ], Track.order(:title).pluck(:title)
    assert_equal latin1.b, Track.find_by(title: "caf\u00E9").path.b
  end

  test "scan_music_directory prefers the tags over a file name that is not valid UTF-8" do
    stub_ffprobe('{"format": {"tags": {"title": "Café"}}}')
    write_latin1_music_file("caf\xE9.mp3".b)

    assert_equal 1, Track.scan_music_directory
    assert_equal "Café", Track.sole.title
  end

  test "scan_music_directory skips a file whose extension is not valid UTF-8 and carries on" do
    stub_ffprobe("{}", exit_status: 1)
    write_music_file("a.mp3")
    write_latin1_music_file("b.MP\xFF".b)
    write_music_file("d.mp3")

    assert_equal 2, Track.scan_music_directory
    assert_equal [ "a", "d" ], Track.order(:title).pluck(:title)
  end

  test "a track whose path is not valid UTF-8 can be listed and converted to a slug" do
    path = "/music/\xC4lbum/s\xF6ng.flac".b.force_encoding(Encoding::UTF_8)

    assert_equal "s-ng-flac", Track.create_id_from_path(path)
    track = build_track(path: path, slug: Track.unique_slug_for(path)).tap(&:save!)
    assert_equal path.b, Track.find(track.id).path.b
    assert_includes build_track(path: path, slug: "other").tap(&:valid?).errors[:path], "has already been taken"
    assert_includes build_track(path: " ").tap(&:valid?).errors[:path], "can't be blank"
  end

  test "scan_music_directory reads tags from ffprobe" do
    stub_ffprobe('{"format": {"tags": {"TITLE": "Real Title", "artist": "Someone", "album": ""}}}')
    path = write_music_file("it's a $(touch pwned) `song`; -x.mp3")

    assert_equal 1, Track.scan_music_directory

    track = Track.sole
    assert_equal "Real Title", track.title
    assert_equal "Someone", track.artist
    assert_equal "Unknown", track.album
    # The path reaches ffprobe as one untouched argument, after "--".
    assert_equal [ "--", path ], File.readlines(@ffprobe_args, chomp: true).last(2)
    assert_empty Dir.glob("**/pwned", base: @tmp_root)
  end

  test "scan_music_directory falls back to the file name when ffprobe is missing or prints garbage" do
    write_music_file("one.mp3")
    Rails.configuration.dash_config.ffprobe_path = File.join(@tmp_root, "no-such-ffprobe")
    assert_equal 1, Track.scan_music_directory
    assert_equal "one", Track.sole.title

    Track.delete_all
    stub_ffprobe("not json")
    assert_equal 1, Track.scan_music_directory
    assert_equal "one", Track.sole.title
  end

  test "scan_music_directory gives up on an ffprobe that hangs and imports the file without tags" do
    Rails.configuration.dash_config.ffprobe_path = write_script("ffprobe", "sleep 30")
    Rails.configuration.dash_config.ffprobe_timeout = 0.2
    write_music_file("one.mp3")
    write_music_file("two.mp3")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_equal 2, Track.scan_music_directory

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_equal [ "one", "two" ], Track.order(:title).pluck(:title)
    assert_equal [ "Unknown" ], Track.distinct.pluck(:artist)
  end
end
