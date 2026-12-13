# frozen_string_literal: true

# The recipe for dropping Thruster from a Rails image deployed with dash: what each of
# its settings becomes in deploy.yml, the app-side checklist, and what dash-proxy
# guarantees for streaming and early hints. Key-by-key detail lives in the Proxy reference.
class Views::Docs::Pages::ServingWithoutThruster < DocsUI::Page
  title "Serving without Thruster"
  eyebrow "Proxy"

  def lead = "dash-proxy already does what Thruster adds in front of Puma, so a Rails image can run Puma alone."

  def content
    why
    mapping
    checklist
    guarantees
    doctor
  end

  private

  def why
    DocsUI::Section("Why drop it") do
      md <<~'MD'
        Rails images ship with [Thruster](https://github.com/basecamp/thruster) in
        front of Puma: `CMD ["./bin/thrust", "./bin/rails", "server"]`. Behind dash
        that is a second proxy in every container. dash-proxy terminates TLS,
        speaks HTTP/2 (and HTTP/3 with `proxy/run/http3`), compresses with a
        BREACH guard, caches by RFC 9111 and buffers bodies with a bounded spool,
        once per host instead of once per container.

        Thruster also sits between dash and Puma at PID 1. Worker signals then
        have to look past it (`master: auto` does), and a Thruster listening on a
        port other than `proxy/app_port` is skipped entirely: dash-proxy reaches
        Puma directly and Thruster serves nothing.

        Thruster stays supported. `dash doctor` warns about both cases (below);
        nothing at deploy time does.
      MD
    end
  end

  def mapping
    DocsUI::Section("Thruster's settings in deploy.yml") do
      md <<~'MD'
        Each Thruster environment variable (or its `THRUSTER_` form), and what
        takes its place:

        | Thruster | dash | Notes |
        |---|---|---|
        | `TLS_DOMAIN` | `proxy/ssl: true` with `proxy/host` | dash-proxy provisions the certificate |
        | `HTTP_PORT`, `TARGET_PORT` | not needed | dash-proxy routes to `proxy/app_port`, which defaults to 80: set it to Puma's port (3000 unless `PORT` says otherwise) |
        | `HTTPS_PORT` | `proxy/run/https_port` | |
        | `H2C_ENABLED` | not needed | that is cleartext HTTP/2 into Thruster; dash-proxy speaks HTTP/2 to clients over TLS, and HTTP/3 with `proxy/run/http3` |
        | `GZIP_COMPRESSION_ENABLED` | `proxy/compress: true` | zstd, br and gzip, best ratio first |
        | `GZIP_COMPRESSION_JITTER` | `proxy/compress/jitter` | on at 32 bytes with compression; 0 turns it off. It slows BREACH down, it does not stop it |
        | `GZIP_COMPRESSION_DISABLE_ON_AUTH` | `proxy/compress/disable_on_auth` | |
        | the cache (on by default) | `proxy/cache/enabled` | off until you turn it on |
        | `CACHE_SIZE` | `proxy/run/cache/memory_size` | |
        | `MAX_CACHE_ITEM_SIZE` | `proxy/cache/max_body` | |
        | `X_SENDFILE_ENABLED` | unsupported | drop `config.action_dispatch.x_sendfile_header` |
        | `MAX_REQUEST_BODY` | `proxy/buffering/max_request_body` | bytes; 0 is unlimited, as in Thruster |
        | `HTTP_READ_TIMEOUT` | `proxy/run/read_timeout` | off by default |
        | `HTTP_IDLE_TIMEOUT` | `proxy/run/idle_timeout` | 60 seconds by default |
        | `HTTP_WRITE_TIMEOUT` | not needed | `proxy/run/write_timeout` is off by default, so streams are never cut |
        | `BAD_GATEWAY_PAGE` | `error_pages_path` | |
        | `FORWARD_HEADERS` | `proxy/forward_headers` | |
        | `LOG_REQUESTS`, `DEBUG` | `proxy/logging`, `proxy/run/debug` | |
        | `ACME_DIRECTORY` | `proxy/run/acme/directory` | |
        | `STORAGE_PATH` | not needed | certificates live in the `dash-proxy-config` volume |

        X-Sendfile has no equivalent: dash-proxy cannot read the app's
        filesystem. With `x_sendfile_header` set, `send_file` answers with the
        header and an empty body, which dash-proxy passes on as it is.
      MD
      DocsUI::Code(<<~YAML, filename: "config/deploy.yml", lexer: :yaml)
        proxy:
          host: app.example.com
          ssl: true
          app_port: 3000        # Puma's port; no Thruster needed
          compress: true
          cache:
            enabled: true       # only when no CDN fronts the app
      YAML
    end
  end

  def checklist
    DocsUI::Section("The migration checklist") do
      md <<~'MD'
        In the app's own repository:

        1. Change the image to `CMD ["./bin/rails", "server"]`.
        2. Check `bin/docker-entrypoint`'s `db:prepare` guard. One that tests `$2`
           and `$3` only matches while `./bin/thrust` is `$1`, so dropping it
           silently stops migrations. Test the last two arguments instead, as
           Rails generates it now:

           ```sh
           if [ "${@: -2:1}" == "./bin/rails" ] && [ "${@: -1:1}" == "server" ]; then
             ./bin/rails db:prepare
           fi
           ```
        3. Remove `HTTP_PORT`, `TARGET_PORT` and `HTTP_WRITE_TIMEOUT` from the
           Dockerfile and deploy.yml. Keep `proxy/app_port` equal to Puma's port.
        4. Set `proxy/compress: true`. Its jitter is on by default; add
           `disable_on_auth: true` for pages that reflect input next to a secret.
        5. Remove `config.action_dispatch.x_sendfile_header`.
        6. Delete any spec that pins the Thruster ports.
        7. Add `gem "dash-puma"` and `plugin :dash` (see
           [Worker processes](/docs/worker-processes)).
        8. Remove `thruster` from the Gemfile, and `bin/thrust`.
        9. Remove a hand-set `WEB_CONCURRENCY` from the deploy env and size the
           workers with `workers:` instead.
        10. If no CDN fronts the app, set `proxy/cache` too: Thruster cached
            public responses by default, dash-proxy caches nothing until asked.
      MD
    end
  end

  def guarantees
    DocsUI::Section("Streaming and early hints") do
      md <<~'MD'
        Thruster passes streams through as they come; so does dash-proxy, with
        buffering on:

        - **Streaming.** Response buffering holds only responses that declare a
          `Content-Length`. Event streams and responses of unknown length,
          `ActionController::Live`, Turbo Streams over SSE, chunked downloads,
          stream straight to the client and are never capped by
          `max_response_body`. `text/event-stream` is never compressed unless
          you name it in `proxy/compress/content_types`.
        - **103 Early Hints.** A `103` the app sends (`request.send_early_hints`,
          Puma's `early_hints true`) reaches the client before the final
          response, buffered or not.
        - **Bounded spooling.** A body past `proxy/buffering/memory` spills to
          disk. `proxy/run/buffering/disk_limit` caps the spill files together:
          past it a request is refused with 413 and a buffered response with 507,
          instead of filling the host's disk. `proxy/run/buffering/dir` moves
          the spool, a path inside the proxy container.

        Every key is in the [Proxy](/docs/proxy) reference.
      MD
    end
  end

  def doctor
    DocsUI::Section("What dash doctor checks") do
      md <<~'MD'
        `dash doctor` (and its `--json`) reads one running container per host,
        under **Thruster**, in one round trip: the names from PID 1 down to the
        master `master: auto` would signal, through any init (`docker run
        --init`, tini, dumb-init) and Thruster, each of them listed by name; and
        the container's `HTTP_PORT` and `THRUSTER_HTTP_PORT` lines, filtered on the host so the rest of its env,
        secrets included, never leaves it. It warns, never fails, when:

        - Thruster (`thrust` or `thruster`) fronts the app server of a role with `workers:` or
          a `scale:` block. Under `master: pid1` it says so: that sends the
          signals to Thruster, which does not pass them on.
        - On a proxied role, Thruster listens on a port other than
          `proxy/app_port`: its `THRUSTER_HTTP_PORT` or `HTTP_PORT` (the prefixed
          one wins), or 80 when neither is set. dash-proxy then routes past it.
          A port variable that differs from `proxy/app_port` warns even when
          no Thruster was seen (a shell entrypoint that did not `exec` hides
          it), worded as "if Thruster runs in this container".
        - PID 1's name could not be read (the container is restarting, or the
          image has no `sh`), so Thruster was not looked for.

        A host running nothing of the role says nothing.
      MD
    end
  end
end
