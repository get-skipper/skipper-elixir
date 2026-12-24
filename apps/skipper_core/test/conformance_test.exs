defmodule Skipper.ConformanceTest do
  @moduledoc "Runs conformance/cases.json, shared by every Skipper port (master copy: get-skipper/skipper)."
  use ExUnit.Case, async: false

  alias Skipper.{Client, Config, FakeApi, Resolver, TestId, Writer}

  @cases_file Path.expand("../../../conformance/cases.json", __DIR__)
  @external_resource @cases_file
  @cases @cases_file |> File.read!() |> Jason.decode!()

  @env ~w(SKIPPER_CACHE_FILE SKIPPER_CACHE_TTL SKIPPER_FAIL_OPEN SKIPPER_SYNC_ALLOW_DELETE)

  setup do
    saved = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)
    file = Path.join(System.tmp_dir!(), "skipper-conf-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      File.rm(file)

      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    %{cache: file}
  end

  defp config(sheet \\ "primary", references \\ []) do
    %Config{
      spreadsheet_id: "sheet-id",
      credentials: {:base64, ""},
      sheet_name: sheet,
      reference_sheets: references
    }
  end

  defp api(tabs) do
    sheets =
      for {{title, rows}, id} <- Enum.with_index(tabs),
          do: {title, id, [["testId", "disabledUntil"] | rows]}

    FakeApi.new(sheets)
  end

  defp entries(tabs, config) do
    {:ok, %{entries: entries}} = Client.fetch_all(api(tabs), config)
    entries
  end

  defp iso(nil), do: nil
  defp iso(dt), do: DateTime.to_iso8601(dt)

  test "normalize" do
    for c <- @cases["normalize"] do
      assert TestId.normalize(c["input"]) == c["expected"]
    end
  end

  test "dates" do
    for c <- @cases["dates"] do
      [entry] = entries([{"primary", [["a > t", c["cell"]]]}], config())
      assert {c["cell"], iso(entry.disabled_until)} == {c["cell"], c["expected"]}
    end
  end

  test "merge" do
    for c <- @cases["merge"] do
      references = Enum.with_index(c["references"], fn rows, i -> {"ref#{i}", rows} end)
      names = Enum.map(references, &elem(&1, 0))
      got = entries([{"primary", c["primary"]} | references], config("primary", names))
      got = Map.new(got, &{TestId.normalize(&1.test_id), iso(&1.disabled_until)})
      assert {c["name"], got} == {c["name"], c["expected"]}
    end
  end

  test "fallback", %{cache: file} do
    System.put_env("SKIPPER_CACHE_FILE", file)
    System.put_env("SKIPPER_CACHE_TTL", "300")
    ok = fn -> {:ok, entries([{"primary", [["a > t", "2999-01-01"]]}], config())} end
    down = fn -> {:error, "API down"} end

    for c <- @cases["fallback"] do
      File.rm(file)
      System.put_env("SKIPPER_FAIL_OPEN", to_string(c["failOpen"]))

      if c["cache"] != "none" do
        key = if c["cache"] == "other-config", do: "other", else: "primary"
        {:ok, _} = Resolver.initialize_with(ok, key)

        if c["cache"] == "expired" do
          data = file |> File.read!() |> Jason.decode!() |> Map.put("ts", 0)
          File.write!(file, Jason.encode!(data))
        end
      end

      result = Resolver.initialize_with(if(c["fetch"] == "ok", do: ok, else: down), "primary")

      if c["source"] == "error" do
        assert {:error, "API down"} = result
      else
        assert {:ok, r} = result
        assert {c["name"], r.source} == {c["name"], c["source"]}
        assert {c["name"], Resolver.enabled?(r, "a > t")} == {c["name"], c["enabled"]}
      end
    end
  end

  test "sync" do
    for c <- @cases["sync"] do
      blank = fn ids -> Enum.map(ids, &[&1, ""]) end
      api = api([{"primary", blank.(c["primary"])}, {"reference", blank.(c["reference"])}])
      System.put_env("SKIPPER_SYNC_ALLOW_DELETE", to_string(c["allowDelete"]))

      assert :ok = Writer.sync_with(api, config("primary", ["reference"]), c["discovered"])

      state = FakeApi.state(api)
      deleted = Enum.map(state.batches, & &1.deleteDimension.range.startIndex)
      appended = Enum.map(state.appended, &hd/1)

      assert {c["name"], deleted, appended} == {c["name"], c["deletedRows"], c["appended"]}
    end
  end
end
