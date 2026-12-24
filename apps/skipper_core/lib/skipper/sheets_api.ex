defmodule Skipper.SheetsApi do
  @moduledoc """
  The four Google Sheets v4 calls Skipper needs. An API handle is
  `{module, client}`; `Skipper.SheetsApi.HTTP` is the real implementation and
  tests can pass an in-memory fake.
  """

  @type api :: {module(), term()}
  @type result(t) :: {:ok, t} | {:error, String.t()}

  @callback get_spreadsheet(client :: term(), spreadsheet_id :: String.t()) :: result(map())
  @callback get_values(client :: term(), spreadsheet_id :: String.t(), range :: String.t()) ::
              result(map())
  @callback append_values(term(), String.t(), String.t(), rows :: [[String.t()]]) ::
              result(term())
  @callback batch_update(term(), String.t(), requests :: [map()]) :: result(term())

  def get_spreadsheet({mod, c}, id), do: mod.get_spreadsheet(c, id)
  def get_values({mod, c}, id, range), do: mod.get_values(c, id, range)
  def append_values({mod, c}, id, range, rows), do: mod.append_values(c, id, range, rows)
  def batch_update({mod, c}, id, requests), do: mod.batch_update(c, id, requests)
end

defmodule Skipper.SheetsApi.HTTP do
  @moduledoc """
  Sheets API over HTTPS (`:httpc`), authenticated with a service-account JWT
  (OAuth 2.0 `jwt-bearer` grant, RS256 signed with `:public_key`).
  """
  @behaviour Skipper.SheetsApi

  @scope "https://www.googleapis.com/auth/spreadsheets"
  @scope_readonly "https://www.googleapis.com/auth/spreadsheets.readonly"
  @default_token_uri "https://oauth2.googleapis.com/token"
  @base "https://sheets.googleapis.com/v4/spreadsheets"
  @timeout 30_000
  @attempts 4
  @retry_statuses [429, 500, 502, 503, 504]

  @doc "The OAuth scope for a handle: the write scope only when `writable` is true."
  @spec scope(boolean()) :: String.t()
  def scope(true), do: @scope
  def scope(false), do: @scope_readonly

  @doc """
  Authenticate and return an API handle `{__MODULE__, client}`.

  Option `:writable` (default: `SKIPPER_MODE=sync`) selects the write scope;
  read-only runs only need a Viewer share and request `spreadsheets.readonly`.

  `SKIPPER_ACCESS_TOKEN` (e.g. from GitHub OIDC + Workload Identity Federation) replaces the
  service-account key: it is used as-is, carries its own scope, and `credentials` is not read.
  """
  @spec new(Skipper.Config.credentials(), keyword()) ::
          {:ok, Skipper.SheetsApi.api()} | {:error, String.t()}
  def new(credentials, opts \\ []) do
    case System.get_env("SKIPPER_ACCESS_TOKEN") do
      token when token not in [nil, ""] -> {:ok, {__MODULE__, %{token: token}}}
      _ -> new_with_key(credentials, opts)
    end
  end

  defp new_with_key(credentials, opts) do
    writable = Keyword.get_lazy(opts, :writable, &Skipper.sync_mode?/0)

    with {:ok, sa} <- Skipper.Config.service_account(credentials),
         {:ok, token} <- access_token(sa, scope(writable)) do
      {:ok, {__MODULE__, %{token: token}}}
    end
  end

  @impl true
  def get_spreadsheet(%{token: t}, id), do: request(:get, "#{@base}/#{enc(id)}", t)

  @impl true
  def get_values(%{token: t}, id, range),
    do: request(:get, "#{@base}/#{enc(id)}/values/#{enc(range)}", t)

  @impl true
  def append_values(%{token: t}, id, range, rows) do
    url = "#{@base}/#{enc(id)}/values/#{enc(range)}:append?valueInputOption=RAW"
    request(:post, url, t, %{values: rows})
  end

  @impl true
  def batch_update(%{token: t}, id, requests),
    do: request(:post, "#{@base}/#{enc(id)}:batchUpdate", t, %{requests: requests})

  defp access_token(sa, scope) do
    email = sa["client_email"]
    pem = sa["private_key"]

    if blank?(email) or blank?(pem) do
      {:error, "credentials missing client_email or private_key"}
    else
      token_uri = if blank?(sa["token_uri"]), do: @default_token_uri, else: sa["token_uri"]
      now = System.os_time(:second)
      header = %{"alg" => "RS256", "typ" => "JWT"}

      header =
        if blank?(sa["private_key_id"]),
          do: header,
          else: Map.put(header, "kid", sa["private_key_id"])

      claims = %{
        "iss" => email,
        "scope" => scope,
        "aud" => token_uri,
        "iat" => now,
        "exp" => now + 3600
      }

      with {:ok, jwt} <- sign(header, claims, pem),
           body =
             URI.encode_query(%{
               "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
               "assertion" => jwt
             }),
           {:ok, %{"access_token" => token}} <-
             http(:post, token_uri, [], {~c"application/x-www-form-urlencoded", body}) do
        {:ok, token}
      else
        {:ok, other} -> {:error, "token response without access_token: #{inspect(other)}"}
        err -> err
      end
    end
  end

  defp sign(header, claims, pem) do
    input = b64(Jason.encode!(header)) <> "." <> b64(Jason.encode!(claims))

    try do
      [entry | _] = :public_key.pem_decode(pem)
      key = :public_key.pem_entry_decode(entry)
      {:ok, input <> "." <> b64(:public_key.sign(input, :sha256, key))}
    rescue
      e -> {:error, "invalid private_key: #{Exception.message(e)}"}
    end
  end

  defp request(method, url, token, json \\ nil) do
    headers = [{~c"authorization", String.to_charlist("Bearer " <> token)}]
    body = if json, do: {~c"application/json", Jason.encode!(json)}, else: nil
    http(method, url, headers, body)
  end

  defp http(method, url, headers, body) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    req =
      case body do
        nil -> {String.to_charlist(url), headers}
        {type, data} -> {String.to_charlist(url), headers, type, data}
      end

    send = fn ->
      :httpc.request(method, req, [ssl: ssl, timeout: @timeout, connect_timeout: @timeout],
        body_format: :binary
      )
    end

    case with_retry(method, send) do
      {:ok, {{_, status, _}, _, resp}} when status in 200..299 ->
        case Jason.decode(resp) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:error, "invalid JSON from #{url}"}
        end

      {:ok, {{_, status, _}, _, resp}} ->
        {:error, "HTTP #{status} from #{url}: #{resp}"}

      {:error, reason} ->
        {:error, "request to #{url} failed: #{inspect(reason)}"}
    end
  end

  # Only reads are retried: repeating an append or a row deletion could corrupt the sheet.
  @doc false
  def with_retry(method, send, sleep \\ &Process.sleep/1, retry \\ 0) do
    case send.() do
      {:ok, {{_, status, _}, headers, _}}
      when method == :get and status in @retry_statuses and retry < @attempts - 1 ->
        delay = retry_delay(retry, :proplists.get_value(~c"retry-after", headers, ~c""))

        Skipper.Log.log(
          "Sheets API returned #{status}; retry #{retry + 1}/#{@attempts - 1} in #{delay}ms"
        )

        sleep.(delay)
        with_retry(method, send, sleep, retry + 1)

      result ->
        result
    end
  end

  # Milliseconds before retry number `retry` (from 0): Retry-After, else 0.5s, 1s, 2s plus jitter.
  @doc false
  def retry_delay(retry, retry_after) do
    # shortcut: only the delta-seconds form of Retry-After; the date form falls back to backoff.
    case Integer.parse(to_string(retry_after)) do
      {seconds, ""} when seconds > 0 ->
        min(seconds, 60) * 1000

      _ ->
        base = 500 * Integer.pow(2, retry)
        base + :rand.uniform(base) - 1
    end
  end

  defp b64(data), do: Base.url_encode64(data, padding: false)
  defp enc(s), do: URI.encode(s, &URI.char_unreserved?/1)
  defp blank?(v), do: v in [nil, ""]
end
