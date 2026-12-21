defmodule Arrow.Disruptions.Overlap do
  @moduledoc """
  Detects disruptions that change service on the same line or route on the same day.

  When two disruptions overlap like this, downstream consumers (e.g. GTFS creator) apply them in
  an arbitrary order, which can produce unexpected service. This module only *finds* overlaps so
  they can be surfaced to users; it does not attempt to resolve them.

  Two disruptions overlap when all of the following hold:

  * neither is archived
  * they share a line (HASTUS exports, limits) or route (Trainsformer exports)
  * there is at least one date, active in both, on which they share that line or route
  * at least one side of the overlap is a service schedule (a HASTUS or Trainsformer export).
    Two limits on the same line are not considered an overlap, because the order in which
    limits are applied does not matter.
  """

  alias Arrow.Disruptions.DisruptionV2
  alias Arrow.Disruptions.Limit
  alias Arrow.Hastus
  alias Arrow.Trainsformer
  alias Arrow.Util.DayOfWeek

  @all_days MapSet.new(1..7)

  @doc """
  Preloads required on each disruption passed to `find_all/1`.
  """
  @spec preloads() :: keyword()
  def preloads do
    [
      limits: [:limit_day_of_weeks, :route],
      hastus_exports: [services: :service_dates],
      trainsformer_exports: [:routes, services: [service_dates: :service_date_days_of_week]]
    ]
  end

  @doc """
  Returns a map from disruption ID to the sorted IDs of the other given disruptions it overlaps
  with. Disruptions without overlaps are not included in the map.

  Disruptions must have the associations from `preloads/0` loaded.
  """
  @spec find_all([DisruptionV2.t()]) :: %{integer() => [integer()]}
  def find_all(disruptions) do
    disruptions
    |> Enum.reject(&(&1.status == :archived))
    |> Enum.flat_map(&segments/1)
    |> Enum.group_by(& &1.key)
    |> Enum.flat_map(fn {_key, segments} -> overlapping_pairs(segments) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, other_ids} -> {id, other_ids |> Enum.uniq() |> Enum.sort()} end)
  end

  # Compares every pair of segments (on the same line/route) from different disruptions, and
  # returns `{id, other_id}` in both directions for each overlapping pair.
  defp overlapping_pairs(segments) do
    for {a, i} <- Enum.with_index(segments),
        b <- Enum.drop(segments, i + 1),
        a.disruption_id != b.disruption_id,
        a.kind == :schedule or b.kind == :schedule,
        overlaps?(a, b),
        pair <- [{a.disruption_id, b.disruption_id}, {b.disruption_id, a.disruption_id}] do
      pair
    end
  end

  @doc false
  # Whether some date is within both segments' date ranges and on a day of week active in both.
  @spec overlaps?(map(), map()) :: boolean()
  def overlaps?(a, b) do
    start_date = Enum.max([a.start_date, b.start_date], Date)
    end_date = Enum.min([a.end_date, b.end_date], Date)
    days = MapSet.intersection(a.days, b.days)

    # Any 7 consecutive days contain every day of the week, so at most 7 dates need checking.
    not Date.after?(start_date, end_date) and
      start_date
      |> Date.range(end_date)
      |> Enum.take(7)
      |> Enum.any?(&MapSet.member?(days, Date.day_of_week(&1)))
  end

  defp segments(%DisruptionV2{} = disruption) do
    limit_segments(disruption) ++
      hastus_segments(disruption) ++ trainsformer_segments(disruption)
  end

  defp limit_segments(%DisruptionV2{id: id, limits: limits}) do
    for %Limit{} = limit <- limits do
      key =
        case limit.route do
          %{line_id: line_id} when not is_nil(line_id) -> {:line, line_id}
          route -> {:route, route.id}
        end

      %{
        disruption_id: id,
        kind: :limit,
        key: key,
        start_date: limit.start_date,
        end_date: limit.end_date,
        days:
          for(dow <- limit.limit_day_of_weeks, dow.active?, into: MapSet.new()) do
            Keyword.fetch!(DayOfWeek.day_name_values(), dow.day_name)
          end
      }
    end
  end

  defp hastus_segments(%DisruptionV2{id: id, hastus_exports: exports}) do
    for %Hastus.Export{line_id: line_id} = export <- exports,
        not is_nil(line_id),
        service <- export.services,
        service.import?,
        service_date <- service.service_dates do
      %{
        disruption_id: id,
        kind: :schedule,
        key: {:line, line_id},
        start_date: service_date.start_date,
        end_date: service_date.end_date,
        days: @all_days
      }
    end
  end

  defp trainsformer_segments(%DisruptionV2{id: id, trainsformer_exports: exports}) do
    for %Trainsformer.Export{} = export <- exports,
        route <- export.routes,
        service <- export.services,
        service_date <- service.service_dates do
      %{
        disruption_id: id,
        kind: :schedule,
        key: {:route, route.route_id},
        start_date: service_date.start_date,
        end_date: service_date.end_date,
        days:
          MapSet.new(
            service_date.service_date_days_of_week,
            &Trainsformer.ServiceDateDayOfWeek.day_number/1
          )
      }
    end
  end
end
