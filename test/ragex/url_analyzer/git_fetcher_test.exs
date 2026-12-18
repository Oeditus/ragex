defmodule Ragex.URLAnalyzer.GitFetcherTest do
  use ExUnit.Case, async: false

  alias Ragex.Dllb.ProjectManager
  alias Ragex.URLAnalyzer.GitFetcher
  alias Ragex.Watcher

  test "analyze_repository cleans up temp dir, does not watch it, and leaves no active temp project" do
    base =
      Path.join(System.tmp_dir!(), "ragex_git_fetcher_test_#{System.unique_integer([:positive])}")

    repo_dir = Path.join(base, "sample.git")
    File.mkdir_p!(Path.join(repo_dir, "lib"))

    on_exit(fn -> File.rm_rf(base) end)

    File.write!(Path.join(repo_dir, "README.md"), "# Sample\n")

    File.write!(
      Path.join(repo_dir, "lib/sample.ex"),
      """
      defmodule Sample do
        def hello, do: :world
      end
      """
    )

    {_, 0} = System.cmd("git", ["init", "-q"], cd: repo_dir)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: repo_dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: repo_dir)
    {_, 0} = System.cmd("git", ["add", "."], cd: repo_dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "initial"], cd: repo_dir)

    prev_project = ProjectManager.active_project()

    assert {:ok, report} = GitFetcher.analyze_repository("file://#{repo_dir}")
    assert report.readme =~ "# Sample"

    assert ProjectManager.active_project() == prev_project

    if Process.whereis(Watcher) do
      watched = Watcher.list_watched()
      refute Enum.any?(watched, &String.contains?(&1, "ragex_git_"))
    end
  end
end
