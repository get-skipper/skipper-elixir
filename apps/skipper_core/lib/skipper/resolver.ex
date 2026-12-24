defmodule Skipper.Resolver do
  @moduledoc """
  Decides whether a test runs. Tests not in the spreadsheet always run
  (opt-out model); a test with a future `disabledUntil` is skipped.
  """

  alias Skipper.{Client, Log, QuarantinePolicy, TestId}

  @default_cache_file ".skipper-cache.json"
  @default_ttl 300

  @type t :: %__MODULE__{
          cache: %{String.t() => DateTime.t() | nil},
          details: %{String.t() => %{String.t() => String.t()}},
          source: String.t() | nil
        }
  defstruct cache: %{}, details: %{}, source: nil

  @doc "Fetch the spreadsheet once. See `initialize_with/1` for the fallback rules."
  @spec initialize(Skipper.Config.t()) :: {:ok, t()} | {:error, String.t()}
  def initialize(config) do
    initialize_with(
      fn ->
        with {:ok, api} <- Skipper.SheetsApi.HTTP.new(config.credentials),
             {:ok, %{entries: entries}} <- Client.fetch_all(api, config) do
          {:ok, entries}
        end
      end,
      Skipper.Config.cache_key(config)
    )
  end

  @doc """
  Build the resolver from `fetch` (returns `{:ok, entries}`). If it fails: use
  the disk cache (`SKIPPER_CACHE_FILE`, default `.skipper-cache.json`) when
  younger than `SKIPPER_CACHE_TTL` seconds (default 300, `0` disables it);
  else, with `SKIPPER_FAIL_OPEN` (default true), run every test; else error.

  The disk cache is written and read under `key` (see `Skipper.Config.cache_key/1`):
  a cache for another spreadsheet/sheet, or an old file without a key, is ignored.
  """
  @spec initialize_with((-> {:ok, [Client.entry()]} | {:error, String.t()}), String.t()) ::
          {:ok, t()} | {:error, String.t()}
  def initialize_with(fetch, key \\ "") do
    Log.log("initializing resolver")
    cache_file = env("SKIPPER_CACHE_FILE") || @default_cache_file

    ttl =
      case Integer.parse(env("SKIPPER_CACHE_TTL") || "") do
        {n, ""} when n >= 0 -> n
        _ -> @default_ttl
      end

    fail_open =
      String.downcase(String.trim(System.get_env("SKIPPER_FAIL_OPEN", "true"))) != "false"

    result =
      try do
        fetch.()
      rescue
        e -> {:error, Exception.message(e)}
      end

    loaded =
      case result do
        {:ok, entries} ->
          cache = Map.new(entries, &{TestId.normalize(&1.test_id), &1.disabled_until})

          details =
            for e <- entries, d = e[:details], d not in [nil, %{}], into: %{} do
              {TestId.normalize(e.test_id), d}
            end

          resolver = %__MODULE__{cache: cache, details: details, source: "api"}
          Log.log("loaded #{map_size(cache)} test entries from spreadsheet")
          if ttl > 0, do: write_disk_cache(cache_file, resolver, key)
          {:ok, resolver}

        {:error, reason} ->
          cached = if ttl > 0, do: read_disk_cache(cache_file, ttl, key)

          cond do
            cached ->
              {age, resolver} = cached
              Log.warn("API failed (#{reason}), using cache (#{round(age)}s old)")
              {:ok, resolver}

            fail_open ->
              Log.warn("API failed (#{reason}), no valid cache — running all tests (fail-open)")
              {:ok, %__MODULE__{source: "fail-open"}}

            true ->
              {:error, reason}
          end
      end

    # After the fallbacks: a policy failure must not turn into one of them.
    with {:ok, resolver} <- loaded,
         :ok <- QuarantinePolicy.check_max_quarantine(resolver.cache) do
      {:ok, resolver}
    end
  end

  @spec enabled?(t(), String.t()) :: boolean()
  def enabled?(%__MODULE__{cache: cache}, test_id) do
    case Map.get(cache, TestId.normalize(test_id)) do
      nil -> true
      until -> DateTime.compare(DateTime.utc_now(), until) != :lt
    end
  end

  @doc "Instant the test is re-enabled (midnight UTC after the sheet date), or nil."
  def disabled_until(%__MODULE__{cache: cache}, test_id),
    do: Map.get(cache, TestId.normalize(test_id))

  @doc "`[skipper] Test disabled until <sheet date>`."
  def skip_message(resolver, test_id) do
    case disabled_until(resolver, test_id) do
      nil -> "[skipper] Test disabled"
      until -> "[skipper] Test disabled until #{Date.add(DateTime.to_date(until), -1)}"
    end
  end

  @doc "Add or override entries (test ID → re-enable instant). Handy in tests."
  def put(%__MODULE__{cache: cache} = r, entries) do
    %{r | cache: Enum.into(entries, cache, fn {k, v} -> {TestId.normalize(k), v} end)}
  end

  defp env(name) do
    case System.get_env(name) do
      v when v in [nil, ""] -> nil
      v -> v
    end
  end

  defp write_disk_cache(path, %{cache: cache, details: details}, key) do
    entries = Map.new(cache, fn {k, v} -> {k, v && DateTime.to_iso8601(v)} end)

    payload =
      Jason.encode!(%{
        key: key,
        ts: System.os_time(:millisecond) / 1000,
        entries: entries,
        details: details
      })

    case File.write(path, payload) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.warn("could not write API cache to #{path}: #{:file.format_error(reason)}")
    end
  end

  defp read_disk_cache(path, ttl, key) do
    with {:ok, data} <- File.read(path),
         {:ok, %{"ts" => ts, "entries" => entries} = disk}
         when is_number(ts) and is_map(entries) <- Jason.decode(data),
         # Files without a key (older versions) or with another key are a miss.
         true <- Map.get(disk, "key") == key,
         age = System.os_time(:millisecond) / 1000 - ts,
         true <- age <= ttl do
      cache = Map.new(entries, fn {k, v} -> {k, parse_dt(v)} end)
      {age, %__MODULE__{cache: cache, details: Map.get(disk, "details", %{}), source: "cache"}}
    else
      _ -> nil
    end
  end

  defp parse_dt(nil), do: nil

  defp parse_dt(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end
