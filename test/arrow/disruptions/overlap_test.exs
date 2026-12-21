defmodule Arrow.Disruptions.OverlapTest do
  use Arrow.DataCase, async: true

  import Arrow.Factory

  alias Arrow.Disruptions
  alias Arrow.Disruptions.Overlap
  alias Arrow.Limits.LimitDayOfWeek
  alias Arrow.Repo
  alias Arrow.Trainsformer

  defp hastus_disruption(line, date_ranges, attrs \\ []) do
    disruption = insert(:disruption_v2, Keyword.merge([mode: :subway], attrs))

    insert(:hastus_export,
      disruption: disruption,
      line: line,
      services: [
        build(:hastus_service,
          service_dates:
            for {start_date, end_date} <- date_ranges do
              build(:hastus_service_date, start_date: start_date, end_date: end_date)
            end
        )
      ]
    )

    disruption
  end

  defp limit_disruption(route, start_date, end_date, day_names) do
    disruption = insert(:disruption_v2, mode: :subway)

    insert(:limit,
      disruption: disruption,
      route: route,
      start_date: start_date,
      end_date: end_date,
      limit_day_of_weeks:
        for(day_name <- day_names, do: %LimitDayOfWeek{day_name: day_name, active?: true})
    )

    disruption
  end

  defp trainsformer_disruption(route, start_date, end_date, day_names) do
    disruption = insert(:disruption_v2, mode: :commuter_rail)

    Repo.insert!(%Trainsformer.Export{
      s3_path: "s3://trainsformer-export-#{System.unique_integer([:positive])}",
      disruption_id: disruption.id,
      routes: [%Trainsformer.Route{route_id: route.id}],
      services: [
        %Trainsformer.Service{
          name: "service-#{System.unique_integer([:positive])}",
          service_dates: [
            %Trainsformer.ServiceDate{
              start_date: start_date,
              end_date: end_date,
              service_date_days_of_week:
                for(
                  day_name <- day_names,
                  do: %Trainsformer.ServiceDateDayOfWeek{day_name: day_name}
                )
            }
          ]
        }
      ]
    })

    disruption
  end

  describe "list_overlaps/0" do
    test "detects HASTUS exports on the same line with overlapping dates" do
      line = insert(:gtfs_line, long_name: "Orange Line")
      a = hastus_disruption(line, [{~D[2025-03-01], ~D[2025-03-10]}])
      b = hastus_disruption(line, [{~D[2025-03-08], ~D[2025-03-20]}])

      assert Disruptions.list_overlaps() == %{a.id => [b.id], b.id => [a.id]}
    end

    test "ignores HASTUS exports on different lines or dates" do
      line = insert(:gtfs_line)
      other_line = insert(:gtfs_line)
      a = hastus_disruption(line, [{~D[2025-03-01], ~D[2025-03-10]}])
      b = hastus_disruption(line, [{~D[2025-03-11], ~D[2025-03-20]}])
      c = hastus_disruption(other_line, [{~D[2025-03-01], ~D[2025-03-10]}])

      assert Disruptions.list_overlaps() == %{}
      assert Disruptions.list_overlaps(a) == []
      assert Disruptions.list_overlaps(b) == []
      assert Disruptions.list_overlaps(c) == []
    end

    test "ignores archived disruptions and HASTUS services that aren't imported" do
      line = insert(:gtfs_line)
      a = hastus_disruption(line, [{~D[2025-03-01], ~D[2025-03-10]}])
      _archived = hastus_disruption(line, [{~D[2025-03-01], ~D[2025-03-10]}], status: :archived)

      not_imported = insert(:disruption_v2, mode: :subway)

      insert(:hastus_export,
        disruption: not_imported,
        line: line,
        services: [
          build(:hastus_service,
            import?: false,
            service_dates: [
              build(:hastus_service_date, start_date: ~D[2025-03-01], end_date: ~D[2025-03-10])
            ]
          )
        ]
      )

      assert Disruptions.list_overlaps(a) == []
    end

    test "detects a limit overlapping a HASTUS export on the route's line" do
      line = insert(:gtfs_line, long_name: "Orange Line")
      route = insert(:gtfs_route, line: line)

      # 2025-03-01 is a Saturday
      a = hastus_disruption(line, [{~D[2025-03-01], ~D[2025-03-31]}])
      b = limit_disruption(route, ~D[2025-02-01], ~D[2025-06-01], [:saturday, :sunday])

      assert Disruptions.list_overlaps() == %{a.id => [b.id], b.id => [a.id]}
    end

    test "does not consider two limits on the same line an overlap" do
      line = insert(:gtfs_line)
      route = insert(:gtfs_route, line: line)

      limit_disruption(route, ~D[2025-03-01], ~D[2025-03-31], [:saturday])
      limit_disruption(route, ~D[2025-03-01], ~D[2025-03-31], [:saturday])

      assert Disruptions.list_overlaps() == %{}
    end

    test "detects Trainsformer exports on the same route on a shared day of week" do
      route = insert(:gtfs_route, id: "CR-Worcester", long_name: "Framingham/Worcester Line")

      a = trainsformer_disruption(route, ~D[2025-03-01], ~D[2025-03-31], [:saturday, :sunday])
      b = trainsformer_disruption(route, ~D[2025-03-15], ~D[2025-04-30], [:sunday])
      _weekday = trainsformer_disruption(route, ~D[2025-03-01], ~D[2025-03-31], [:monday])

      assert Disruptions.list_overlaps() == %{a.id => [b.id], b.id => [a.id]}
    end
  end

  describe "list_overlaps/1" do
    test "returns no overlaps for an unsaved disruption" do
      assert Disruptions.list_overlaps(%Arrow.Disruptions.DisruptionV2{}) == []
    end
  end

  describe "overlaps?/2" do
    defp segment(start_date, end_date, days),
      do: %{start_date: start_date, end_date: end_date, days: MapSet.new(days)}

    test "is false when ranges don't intersect" do
      refute Overlap.overlaps?(
               segment(~D[2025-03-01], ~D[2025-03-02], 1..7),
               segment(~D[2025-03-03], ~D[2025-03-04], 1..7)
             )
    end

    test "is false when the intersection contains no shared active day" do
      # 2025-03-03 is a Monday
      refute Overlap.overlaps?(
               segment(~D[2025-03-03], ~D[2025-03-05], [1, 2, 3]),
               segment(~D[2025-03-01], ~D[2025-03-31], [4])
             )
    end

    test "is true when the intersection contains a shared active day" do
      assert Overlap.overlaps?(
               segment(~D[2025-03-01], ~D[2025-03-31], [1]),
               segment(~D[2025-03-01], ~D[2025-03-31], [1, 2])
             )
    end
  end
end
