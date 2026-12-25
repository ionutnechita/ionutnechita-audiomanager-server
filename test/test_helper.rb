ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require "tmpdir"

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # Add more helper methods to be used by all tests here...
  end
end

# Points the music and DASH directories at a throwaway location for the
# duration of a test, so tests never touch music_library/ or public/dash/.
module DashDirectories
  extend ActiveSupport::Concern

  included do
    setup do
      @tmp_root = Dir.mktmpdir("audiomanager-test")
      @music_dir = File.join(@tmp_root, "music")
      @dash_dir = File.join(@tmp_root, "dash")
      FileUtils.mkdir_p([ @music_dir, @dash_dir ])

      config = Rails.configuration.dash_config
      @original_dash_config = config.dup
      config.music_dir = @music_dir
      config.dash_dir = @dash_dir

      # The test environment uses the null store, but the conversion status
      # lives in the cache.
      @original_cache = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
    end

    teardown do
      config = Rails.configuration.dash_config
      @original_dash_config.each_pair { |key, value| config[key] = value }
      Rails.cache = @original_cache
      FileUtils.remove_entry(@tmp_root)
    end
  end

  def create_track(**attributes)
    Track.create!({ title: "Song", artist: "Artist", album: "Album", format: "mp3",
                    path: File.join(@music_dir, "song.mp3"), slug: "song-mp3" }.merge(attributes))
  end

  # Installs an executable shell script standing in for ffmpeg or ffprobe.
  def write_script(name, body)
    path = File.join(@tmp_root, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  def write_dash_file(relative_path, content)
    write_file(@dash_dir, relative_path, content)
  end

  def write_music_file(relative_path, content = "not really audio")
    write_file(@music_dir, relative_path, content)
  end

  private

  def write_file(root, relative_path, content)
    path = File.join(root, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end
end
