# Audiomanager Server

A small Rails API that turns a directory of audio files into a library that can
be streamed with MPEG-DASH.

It scans a music directory, reads the tags of every audio file with `ffprobe`,
converts tracks on demand to Opus/DASH with `ffmpeg` in a background job, and
serves the resulting manifests and segments. A single-page player
(`public/index.html`, built on dash.js) is served at `/`.

## How it works

1. `POST /api/tracks/rescan` walks the music directory and creates a `Track`
   row for every `.mp3`, `.flac`, `.wav`, `.ogg` and `.m4a` file. Title, artist
   and album come from the file's tags; the file name is used when there are
   none (a name that is not valid UTF-8 is read as Windows-1252/ISO-8859-1
   for the title). Each track gets a slug derived from its file name;
   converted files already lying under the slug of a newly added track belong
   to a track that no longer exists and are deleted. Tracks
   that are already known get their title, artist and album updated from the
   file's current tags (the slug and the converted files stay as they are). A track
   whose file is no longer on disk is removed, together with its converted
   files. A track is only removed when its file is known to be deleted: it is
   kept when the file cannot be checked (a directory that may not be entered,
   an I/O error, a link whose target is not there), when the scan finds no
   audio file at all, and when a directory on the way to the file is now
   completely empty — which is what a music directory, or a directory inside
   it, on an unmounted disk looks like. To have the tracks of an emptied
   directory removed, delete the directory itself. A directory that has
   taken the place of a track's file removes the track once there is
   something in it; an empty one, or a link to a directory, does not. Only
   the track's own path is looked at: a track imported from a former music
   directory stays for as long as its file exists there. A disk whose mount
   point is not empty while the disk is not mounted (it holds a marker file,
   say) is not recognised as unmounted: its tracks are removed.
2. `POST /api/prepare-dash` queues a `DashConversionJob` for a track. The job
   runs `ffmpeg` and writes `manifest.mpd` and `stream.m4s` to
   `<DASH directory>/<slug>/`.
3. The client polls `GET /api/status/:id` until the status is `ready`, then
   plays `/dash/<slug>/manifest.mpd`.

The conversion status (`not_started`, `processing`, `error`, `ready`) is kept
in the Rails cache; a track is `ready` whenever its manifest exists on disk. A
conversion that has been `processing` for 10 minutes longer than the ffmpeg
time limit (`FFMPEG_TIMEOUT`, so 70 minutes by default) is considered lost and
can be requested again. The time counts from the request and again from the
moment the job starts, so a job that waits that long in the queue is treated
as lost too. Should both jobs run in the end, only one converts the track: the
job at work holds a lock on it, and the other one finds the lock or the
finished files and does nothing.

A failed conversion is tried three times, a few seconds apart. The track stays
`processing` between the attempts and becomes `error` when the last one fails.

## API

All responses are JSON unless noted.

| Method | Path | Description |
| --- | --- | --- |
| `GET` | `/api/tracks` | List all tracks, ordered by `id`: `id`, `title`, `artist`, `album`, `format`, `dash_url` (`null` until converted). Optional `limit` (1 to 1000) and `offset` (0 or more) select a page; see below. |
| `POST` | `/api/tracks/rescan` | Start a rescan of the music directory in the background. Only one scan runs at a time. |
| `POST` | `/api/prepare-dash` | Queue the conversion of a track. Body: `{"track": {"track_id": 1}}`. Returns `{"status": "processing", ...}`, or the `ready` status if the track is already converted. `400` without a track id, `404` for an unknown track, `503` if the job queue is unreachable. |
| `GET` | `/api/status/:id` | Conversion status of a track: `{"status": "not_started"}`, `{"status": "processing", "started_at": ...}`, `{"status": "error", "error": ...}` or `{"status": "ready", "url": "/dash/<slug>/manifest.mpd"}`. |
| `GET` | `/api/stream/:id` | Redirect to the track's DASH manifest; `400` if it is not converted yet. |
| `GET` | `/dash/<slug>/<file>` | DASH manifest and media files (supports `HEAD` and `Range`). Not JSON. |
| `GET` | `/hello` | `{"message": "Hello World!"}` |
| `GET` | `/up` | Health check: `200` when the app has booted. |
| `GET` | `/` | The bundled web player. |

Unknown routes answer `{"error": "Resource not found", "status": 404}`. A
request that Rails itself turns down is answered in the same shape, for
example `{"error": "Bad Request", "status": 400}` for a JSON body that cannot
be parsed.

Example:

```sh
curl -X POST http://localhost:8080/api/tracks/rescan
curl http://localhost:8080/api/tracks
curl -X POST http://localhost:8080/api/prepare-dash \
  -H 'Content-Type: application/json' -d '{"track": {"track_id": 1}}'
curl http://localhost:8080/api/status/1
```

### Pagination

`GET /api/tracks` returns the whole library by default. For a large library
pass `limit`, `offset` or both to read it a page at a time:

```sh
curl 'http://localhost:8080/api/tracks?limit=100&offset=200'
```

The response body has the same shape (a JSON array of tracks). When either
parameter is given, the `X-Total-Count` response header carries the number of
tracks in the library. A value that is not a whole number in the allowed range
is answered with `400`.

### Authentication

The API is open by default. If the `API_TOKEN` environment variable is set, the
two requests that start work on the server (`POST /api/tracks/rescan` and
`POST /api/prepare-dash`) must send `Authorization: Bearer <token>` and are
answered with `401` otherwise. Read-only endpoints and DASH files stay public.
The bundled web player does not send a token, so its "Rescan" and "Prepare
DASH" buttons only work when `API_TOKEN` is not set.

## Requirements

- Ruby 3.4.13 (see `.ruby-version`) and Bundler
- `ffmpeg` and `ffprobe` on the `PATH` (ffmpeg must be built with libopus)
- SQLite 3
- Redis, in production only (job queue for Sidekiq)

## Setup

```sh
bundle install
bin/rails db:prepare
bin/rails server          # http://localhost:8080
```

Put audio files in `music_library/` (or point `MUSIC_DIR` elsewhere), open
`http://localhost:8080/` and press "Rescan".

In development, jobs run inside the web process (Active Job's async adapter)
and the status cache is in memory, so nothing else needs to run. In production
jobs go through Sidekiq:

```sh
bundle exec sidekiq -C config/sidekiq.yml
```

`Procfile` defines both processes (`web` and `worker`) for foreman-style
process managers.

## Configuration

Environment variables, all optional unless noted:

| Variable | Default | Purpose |
| --- | --- | --- |
| `MUSIC_DIR` | `music_library/` in the app | Directory that is scanned for audio files. A relative path is taken from the application directory, whatever directory the process is started from. |
| `DASH_DIR` | `public/dash/` in the app | Directory the converted tracks are written to and served from. A relative path is taken from the application directory as well. |
| `FFMPEG_PATH` | `ffmpeg` | ffmpeg executable used for conversions. |
| `FFPROBE_PATH` | `ffprobe` | ffprobe executable used to read tags. |
| `FFMPEG_TIMEOUT` | `3600` | Seconds a conversion may run before ffmpeg is killed and the track is marked as failed. |
| `FFPROBE_TIMEOUT` | `30` | Seconds ffprobe may take to read the tags of one file; after that the file is imported without tags. |
| `API_TOKEN` | unset | Bearer token required for rescans and conversions (see above). |
| `CORS_ORIGINS` | `*` | Comma-separated list of origins allowed to call the API from a browser. |
| `REDIS_URL` | `redis://localhost:6379/0` | Redis used by Sidekiq. |
| `SIDEKIQ_CONCURRENCY` | number of CPUs | Sidekiq threads, i.e. conversions running in parallel. |
| `PORT` | `8080` | Port Puma listens on. |
| `RAILS_MAX_THREADS` | `3` | Puma threads. |
| `RAILS_LOG_LEVEL` | `info` | Log level in production. |
| `RAILS_MASTER_KEY` | — | Required in production to decrypt `config/credentials.yml.enc` (or provide `config/master.key`). |

Other settings (allowed file extensions, segment duration) are in
`config/initializers/dash_config.rb`.

## Tests and checks

```sh
bin/rails test        # Minitest suite under test/
bin/rubocop           # style
bin/brakeman          # static security analysis
```

The tests do not need ffmpeg, ffprobe or Redis: both commands are replaced by
small shell scripts, and all files are written to a temporary directory.
GitHub Actions runs the three commands on every push to `main` and `devel` and
on pull requests (`.github/workflows/ci.yml`).

## Deployment notes

- `Dockerfile` builds a production image that includes ffmpeg and runs as a
  non-root user. Thruster listens on port 80 inside the container (set
  `HTTP_PORT` to change it) and the entrypoint runs `bin/rails db:prepare`
  before the server starts.
- The web process and the Sidekiq worker must see the same `storage/`
  directory (SQLite databases, including the cache database that holds the
  conversion status), the same DASH directory and the same music directory.
  Run them in one container or mount shared volumes; persist `storage/` and the
  DASH directory across deployments.
- Production forces HTTPS (`config.force_ssl`), so run it behind a
  TLS-terminating proxy such as the one Kamal sets up.
- `config/deploy.yml` is still the Kamal template (placeholder image, server
  and host names) and does not start a Sidekiq worker or Redis; it has to be
  completed before `bin/kamal deploy` is usable.
- `PendingConversionsCheckJob` re-queues conversions that got stuck, but
  nothing schedules it: the `:scheduler:` section in `config/sidekiq.yml` is
  only read by the `sidekiq-scheduler` gem, which is not installed.
