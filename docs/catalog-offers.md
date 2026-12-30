# Enable release metadata for a selected album

Leave this integration off unless you trust your Prowlarr instance and have permission to search the selected indexers. **Find release** sends the album's credited artist and title to Prowlarr. Prowlarr and its indexers may retain the search terms. Ordinary catalog searches, album browsing, and radio must not call this service.

## Configure the backend

1. In Prowlarr, identify the numeric IDs of the indexers you approve for keyword searches in the Audio category. Do not use a category ID as an indexer ID.
2. Set these variables on the backend only. Inject the API key through your secret manager. Do not put it in a URL, client build, shell history, or repository file.

   | Variable | Value |
   | --- | --- |
   | `PROWLARR_ENABLED` | `true` to opt in. Unset, `false`, or `0` disables the integration. |
   | `PROWLARR_URL` | The direct HTTPS base URL, including any reverse-proxy prefix, without `/api/v1/search`. For a service on the backend's own loopback interface, `http://127.0.0.1:9696` also works. |
   | `PROWLARR_API_KEY_FILE` | Preferred. Absolute path to a read-only key file under the [source service rules](recording-sources.md#private-services). |
   | `PROWLARR_API_KEY` | Alternative to the file. Use exactly one. Sent only in `X-Api-Key`. |
   | `PROWLARR_INDEXER_IDS` | A comma-separated list of 1 to 16 distinct positive integer IDs, for example `7,21`. Empty lists, wildcards, and zero are invalid. |

3. Point the base URL at the final service. The client does not use an environment proxy or follow redirects. Use a certificate the backend trusts. Disable request-header and query logging on any reverse proxy.
4. Restart the backend. If configuration fails, keep offers disabled and correct the named variable. Do not log its value. To switch off the integration, remove `PROWLARR_ENABLED` and restart.

### Compose deployments

The base Compose file does not forward these optional settings. Merely exporting
them on the host will not enable offers. To opt in, keep a separate private
`catalog.compose.yaml` for the API service. Inject the values at deployment;
do not put credentials in the YAML or browser configuration.

```yaml
services:
  backend:
    environment:
      CATALOG_TIMEZONE: ${CATALOG_TIMEZONE:-UTC}
      PROWLARR_ENABLED: "true"
      PROWLARR_URL: ${PROWLARR_URL:?required for release search}
      PROWLARR_INDEXER_IDS: ${PROWLARR_INDEXER_IDS:?select approved indexers}
      PROWLARR_API_KEY: ${PROWLARR_API_KEY:?inject on the API host}
```

Validate with `docker compose -f docker-compose.yml -f catalog.compose.yaml
config --quiet` and use the same file list when recreating the backend. Avoid
printing the expanded configuration. Use a direct trusted HTTPS address
reachable from **inside the backend container**. Its loopback is not the host
or another container. For a local catalog without tracker search, omit the
four `PROWLARR_` entries. If no timezone override is needed either, omit the
whole overlay. No replica credentials or publication DSN belong in the server.

## Check the result

Use **Find release** only on a selected album. Before publication, use **Find recordings → Albums**. The authenticated backend checks the release-group MBID against the active publication or the selected snapshot row before and after the search. It supplies the stored artist and album, never arbitrary search text. The server shares one `prowlarr.Client` and exposes `offersEnabled` only when configuration succeeds. This option is server-wide for signed-in listeners, independent of the Soulseek account list.

The adapter sends one [Prowlarr API v1 search](https://prowlarr.com/docs/api/#/Search) with `type=search`, `categories=3000`, and a repeated `indexerIds` parameter. This works with keyword-only indexers. Each term must fit in 256 UTF-8 bytes. The client reads at most 50 rows and 1 MiB in six seconds, or less if the caller cancels. It admits one request at a time and waits at least one second after response headers before another dispatch. A 429 or 503 pauses new requests according to `Retry-After`, up to 24 hours. Without a usable value the pause is one minute. There is no automatic retry.

An empty list can mean no approved music release matched both names. The adapter drops unsafe display fields and reports incomplete results with `partial`. Only `title`, `indexer`, and `sizeBytes` leave the adapter. These are possible releases, not verified recordings or permission to play or save anything. The adapter never grabs a release or opens a result URL.

To verify the adapter without credentials or an indexer, run `go test -race -count=1 -timeout=30s ./internal/prowlarr` from `backend/`. The tests use local HTTP servers and synthetic metadata.
