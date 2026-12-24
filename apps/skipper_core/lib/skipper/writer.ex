defmodule Skipper.Writer do
  @moduledoc """
  Reconciles the primary sheet with the test IDs discovered in a run: new IDs
  are appended (empty `disabledUntil`); stale rows of the same files are
  deleted only with `SKIPPER_SYNC_ALLOW_DELETE=true`. Existing rows are never
  modified.
  """

  alias Skipper.{Client, Log, SheetsApi, TestId}

  @spec sync(Skipper.Config.t(), [String.t()]) :: :ok | {:error, String.t()}
  def sync(config, discovered) do
    with {:ok, api} <- SheetsApi.HTTP.new(config.credentials, writable: true) do
      sync_with(api, config, discovered)
    end
  end

  @doc """
  The sheet is read once to decide whether anything must change and read again
  right before writing, so appended ids and deleted row indexes come from fresh
  data. Run sync from a single job: this narrows the race (another job
  changing the sheet in between), it does not remove it.
  """
  @spec sync_with(SheetsApi.api(), Skipper.Config.t(), [String.t()]) :: :ok | {:error, String.t()}
  def sync_with(api, config, discovered) do
    Log.log("syncing #{length(discovered)} discovered test IDs")

    # First pass only decides whether there is anything to do.
    with {:ok, first} <- plan(api, config, discovered, true) do
      if first.delete_rows == [] and first.new_rows == [] do
        :ok
      else
        # Another job may have changed the sheet since that read: re-read and recompute.
        with {:ok, plan} <- plan(api, config, discovered, false),
             :ok <- delete_rows(api, config, plan) do
          append_rows(api, config, plan)
        end
      end
    end
  end

  # Reads the primary sheet and works out which rows to delete (0-based sheet
  # indexes) and which rows to append.
  defp plan(api, config, discovered, announce?) do
    with {:ok, %{primary: primary, entries: entries}} <- Client.fetch_all(api, config),
         {:ok, id_idx} <- id_index(primary, config) do
      {:ok,
       %{
         sheet_id: primary.sheet_id,
         sheet_name: primary.sheet_name,
         delete_rows: stale_rows(primary, discovered, announce?),
         new_rows: new_rows(primary, entries, id_idx, discovered)
       }}
    end
  end

  defp id_index(primary, config) do
    case Enum.find_index(primary.header, &(&1 == config.test_id_column)) do
      nil ->
        {:error,
         "column #{inspect(config.test_id_column)} not found in sheet #{inspect(primary.sheet_name)}"}

      i ->
        {:ok, i}
    end
  end

  defp stale_rows(primary, discovered, announce?) do
    discovered_set = MapSet.new(discovered, &TestId.normalize/1)

    owned_files =
      for nid <- discovered_set,
          [file, _] <- [String.split(nid, " > ", parts: 2)],
          into: MapSet.new(),
          do: file

    owned_bases = MapSet.new(owned_files, &Path.basename/1)

    rows =
      for e <- primary.entries,
          nid = TestId.normalize(e.test_id),
          stale?(nid, owned_files, owned_bases, discovered_set),
          do: e.row

    allow? =
      String.downcase(String.trim(System.get_env("SKIPPER_SYNC_ALLOW_DELETE", ""))) == "true"

    cond do
      rows == [] ->
        []

      allow? ->
        rows

      true ->
        if announce? do
          Log.warn(
            "#{length(rows)} orphaned row(s) found but not deleted. " <>
              "Set SKIPPER_SYNC_ALLOW_DELETE=true to prune them."
          )
        end

        []
    end
  end

  defp delete_rows(_api, _config, %{delete_rows: []}), do: :ok

  defp delete_rows(api, config, %{delete_rows: rows, sheet_id: sheet_id}) do
    requests =
      for r <- Enum.sort(rows, :desc) do
        %{
          deleteDimension: %{
            range: %{sheetId: sheet_id, dimension: "ROWS", startIndex: r, endIndex: r + 1}
          }
        }
      end

    with {:ok, _} <- SheetsApi.batch_update(api, config.spreadsheet_id, requests) do
      Log.log("deleted #{length(rows)} rows from spreadsheet")
      :ok
    end
  end

  # Malformed rows (no " > ") are always stale; others only within owned files.
  defp stale?(nid, owned_files, owned_bases, discovered_set) do
    case String.split(nid, " > ", parts: 2) do
      [_] ->
        true

      [file, _] ->
        owned =
          MapSet.member?(owned_files, file) or
            (not String.contains?(file, "/") and MapSet.member?(owned_bases, file))

        owned and not MapSet.member?(discovered_set, nid)
    end
  end

  defp new_rows(primary, entries, id_idx, discovered) do
    # entries includes the reference sheets: an id listed there is not appended.
    existing = MapSet.new(primary.entries ++ entries, &TestId.normalize(&1.test_id))

    {rows, _} =
      Enum.reduce(discovered, {[], existing}, fn id, {rows, seen} ->
        nid = TestId.normalize(id)

        if MapSet.member?(seen, nid) do
          {rows, seen}
        else
          row = List.replace_at(List.duplicate("", length(primary.header)), id_idx, id)
          {[row | rows], MapSet.put(seen, nid)}
        end
      end)

    Enum.reverse(rows)
  end

  defp append_rows(_api, _config, %{new_rows: []}), do: :ok

  defp append_rows(api, config, %{new_rows: rows, sheet_name: sheet_name}) do
    with {:ok, _} <- SheetsApi.append_values(api, config.spreadsheet_id, sheet_name, rows) do
      Log.log("appended #{length(rows)} new test IDs to spreadsheet")
      :ok
    end
  end
end
