defmodule ExpressoUiWeb.ReadingChartComponent do
  use Phoenix.LiveComponent

  @empty [%{elapsed: 0, temp: 0.0, sp: 0.0}, %{elapsed: 0, temp: 0.0, sp: 0.0}]

  def render(assigns) do
    ~H"""
    <div class="box chart-box">
      <%= @svg %>
    </div>
    """
  end

  def mount(socket) do
    {:ok, assign(socket, svg: "")}
  end

  # Contex's smoothed line renderer only emits the SVG path's leading "M" (moveto)
  # once it has seen a second point — with exactly one point it still appends a
  # dangling "C" curve command, producing an invalid `d` attribute. Never hand it
  # fewer than 2 points.
  def update(%{history: []}, socket), do: update(%{history: @empty}, socket)
  def update(%{history: [only]}, socket), do: update(%{history: [only, only]}, socket)
  def update(%{history: history}, socket) do
    t0 = Map.get(hd(history), :t, 0)

    dataset =
      history
      |> Enum.map(fn s ->
        %{
          "elapsed" => Float.round((Map.get(s, :t, 0) - t0) / 1000.0, 0),
          "Temp" => Map.get(s, :temp, 0.0),
          "Setpoint" => Map.get(s, :sp, 0.0)
        }
      end)
      |> Contex.Dataset.new()

    chart =
      Contex.LinePlot.new(dataset,
        mapping: %{x_col: "elapsed", y_cols: ["Temp", "Setpoint"]},
        colour_palette: ["3949ab", "e0a030"]
      )

    svg =
      Contex.Plot.new(500, 260, chart)
      |> Contex.Plot.plot_options(%{legend_setting: :legend_right})
      |> Contex.Plot.axis_labels("elapsed (s)", "Temp (C)")
      |> Contex.Plot.to_svg()

    {:ok, assign(socket, svg: svg)}
  end
end
