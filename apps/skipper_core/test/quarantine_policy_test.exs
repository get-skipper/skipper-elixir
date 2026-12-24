defmodule Skipper.QuarantinePolicyTest do
  use ExUnit.Case, async: false

  alias Skipper.{Report, Resolver}

  @env ~w(SKIPPER_CACHE_FILE SKIPPER_CACHE_TTL SKIPPER_FAIL_OPEN SKIPPER_STALE_DAYS
          SKIPPER_MAX_QUARANTINE_DAYS SKIPPER_MAX_QUARANTINE_FAIL)

  setup do
    saved = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)
    file = Path.join(System.tmp_dir!(), "skipper-policy-#{System.unique_integer([:positive])}")
    System.put_env("SKIPPER_CACHE_FILE", file)

    on_exit(fn ->
      File.rm(file)

      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  # The instant a test disabled through today + days runs again.
  defp enabled_at(days),
    do: DateTime.new!(Date.add(Date.utc_today(), days + 1), ~T[00:00:00], "Etc/UTC")

  defp entry(id, days, details \\ %{}),
    do: %{test_id: id, disabled_until: enabled_at(days), details: details}

  test "report keeps source and columns through the disk cache" do
    entries = [entry("a", 2, %{"owner" => "ann"}), entry("today", -1), entry("old", -40)]
    {:ok, _} = Resolver.initialize_with(fn -> {:ok, entries} end)
    {:ok, r} = Resolver.initialize_with(fn -> {:error, "boom"} end)
    System.put_env("SKIPPER_STALE_DAYS", "30")

    report = Report.build(r.cache, [], [], source: r.source, details: r.details)

    assert report.source == "cache"
    day = Date.to_iso8601(Date.add(Date.utc_today(), 2))
    assert report.tests == [%{"owner" => "ann", "test_id" => "a", "disabled_until" => day}]
    assert report.expired_today == ["today"]
    assert report.stale == ["old"]
    assert Report.markdown(report) =~ "⚠️ Skip list source: `cache`"
  end

  test "max quarantine fails the load only when asked" do
    fetch = fn -> {:ok, [entry("ok", 10), entry("long", 11)]} end
    System.put_env("SKIPPER_MAX_QUARANTINE_DAYS", "10")
    assert {:ok, _} = Resolver.initialize_with(fetch)

    System.put_env("SKIPPER_MAX_QUARANTINE_FAIL", "true")
    assert {:error, message} = Resolver.initialize_with(fetch)
    assert String.ends_with?(message, ": long")
  end
end
