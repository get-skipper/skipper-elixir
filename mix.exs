defmodule SkipperElixir.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "1.3.1",
      start_permanent: Mix.env() == :prod,
      deps: []
    ]
  end
end
