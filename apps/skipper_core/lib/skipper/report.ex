defmodule Skipper.Report do
  @moduledoc "Quarantine-debt summary emitted at the end of a run."

  alias Skipper.QuarantinePolicy

  @doc """
  `entries`: resolver cache; `suppressed`: IDs skipped in this run;
  `re_enabled`: IDs that ran although listed with an already expired date.
  Options `:source` and `:details` come from the resolver.
  """
  def build(entries, suppressed, re_enabled, opts \\ []) do
    now = DateTime.utc_now()
    week = DateTime.add(now, 7 * 86_400, :second)
    active = for {_, d} <- entries, d != nil, DateTime.compare(d, now) == :gt, do: d
    details = Keyword.get(opts, :details, %{})
    stale_days = QuarantinePolicy.days_from_env("SKIPPER_STALE_DAYS")

    tests =
      for {id, until} <- entries, until != nil, DateTime.compare(until, now) == :gt do
        last_day = until |> DateTime.to_date() |> Date.add(-1) |> Date.to_iso8601()

        details
        |> Map.get(id, %{})
        |> Map.merge(%{"test_id" => id, "disabled_until" => last_day})
      end

    # Days since a test was enabled again, 0 on the first day.
    ages =
      for {id, until} <- entries, until != nil, DateTime.compare(until, now) != :gt do
        {id, Date.diff(DateTime.to_date(now), DateTime.to_date(until))}
      end

    %{
      generated_at: DateTime.to_iso8601(now),
      currently_suppressed: length(active),
      suppressed_this_run: suppressed |> Enum.uniq() |> Enum.sort(),
      expiring_this_week: Enum.count(active, &(DateTime.compare(&1, week) != :gt)),
      re_enabled_this_run: re_enabled |> Enum.uniq() |> Enum.sort(),
      quarantine_days_debt:
        active |> Enum.map(&max(div(DateTime.diff(&1, now), 86_400), 0)) |> Enum.sum(),
      source: Keyword.get(opts, :source),
      tests: Enum.sort_by(tests, & &1["test_id"]),
      expired_today: Enum.sort(for {id, 0} <- ages, do: id),
      stale: Enum.sort(for {id, age} <- ages, stale_days != nil and age > stale_days, do: id)
    }
  end

  def markdown(r) do
    table = """
    ## Skipper Quarantine Report

    | Metric | Value |
    |--------|-------|
    | Currently suppressed | #{r.currently_suppressed} |
    | Suppressed this run | #{length(r.suppressed_this_run)} |
    | Expiring this week | #{r.expiring_this_week} |
    | Re-enabled this run | #{length(r.re_enabled_this_run)} |
    | Quarantine-days debt | #{r.quarantine_days_debt} |

    """

    source =
      case r.source do
        nil -> ""
        "api" -> "Skip list source: `api`\n\n"
        other -> "⚠️ Skip list source: `#{other}`\n\n"
      end

    described =
      for t <- r.tests,
          extra = Enum.flat_map(["owner", "reason", "issue"], &List.wrap(t[&1])),
          extra != [],
          into: "" do
        "- `#{t["test_id"]}` until #{t["disabled_until"]} · #{Enum.join(extra, " · ")}\n"
      end

    described = if described == "", do: "", else: "### Quarantined\n\n#{described}\n"

    lists =
      for {title, ids} <- [
            {"Stale", r.stale},
            {"Suppressed this run", r.suppressed_this_run},
            {"Re-enabled this run", r.re_enabled_this_run}
          ],
          ids != [],
          into: "" do
        "### #{title}\n\n" <> Enum.map_join(ids, "", &"- `#{&1}`\n") <> "\n"
      end

    table <> source <> described <> lists
  end

  @doc """
  Append the markdown to `$GITHUB_STEP_SUMMARY` (else print it) and write
  `skipper-report.json` in the current directory.
  """
  def emit(report) do
    md = markdown(report)

    case System.get_env("GITHUB_STEP_SUMMARY") do
      path when path not in [nil, ""] -> File.write!(path, md, [:append])
      _ -> IO.puts(md)
    end

    File.write!("skipper-report.json", Jason.encode!(report, pretty: true))
  end
end
