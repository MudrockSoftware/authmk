defmodule Authmk.MixAuthModuleTest do
  # How mix tasks find the auth module when --auth isn't given: runs them in
  # small projects of their own. Changes the current Mix project and
  # directory: not async.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Authmk.Info

  @moduletag :tmp_dir

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "the app's only auth module is used", %{tmp_dir: dir} do
    in_app(dir, :authmk_one_auth, ["AuthmkOneAuth.Auth"], fn ->
      # Nothing migrated yet, so its checks fail.
      assert_raise Mix.Error, ~r/checks failed/, fn -> Info.run([]) end
    end)

    assert output() =~ "Auth module:  AuthmkOneAuth.Auth"
  end

  test "no auth module: the task says how to define one", %{tmp_dir: dir} do
    in_app(dir, :authmk_no_auth, [], fn ->
      assert_raise Mix.Error, ~r/No auth module found/, fn -> Info.run([]) end
    end)
  end

  test "several auth modules: the task asks which", %{tmp_dir: dir} do
    in_app(dir, :authmk_two_auths, ["AuthmkTwoAuths.Auth", "AuthmkTwoAuths.Admin"], fn ->
      assert_raise Mix.Error, ~r/Found several auth modules: .*Pick one with --auth/, fn ->
        Info.run([])
      end
    end)
  end

  defp in_app(dir, app, auth_modules, fun) do
    File.mkdir_p!(Path.join(dir, "lib"))

    # authmk itself is already loaded: its code paths and protocols stay.
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{Macro.camelize("#{app}")}.MixProject do
      use Mix.Project

      def project do
        [app: :#{app}, version: "1.0.0", prune_code_paths: false, consolidate_protocols: false]
      end
    end
    """)

    File.write!(
      Path.join(dir, "lib/auth.ex"),
      ["defmodule #{Macro.camelize("#{app}")} do\nend\n"] ++
        for module <- auth_modules do
          """
          defmodule #{module} do
            use Authmk, otp_app: :#{app}, repo: Authmk.Test.Repo, base_url: "http://localhost:4000"
          end
          """
        end
    )

    Mix.Project.in_project(app, dir, [build_path: Path.join(dir, "_build")], fn _project ->
      fun.()
    end)
  after
    # Back in authmk, Mix prints "==> authmk" once: here, not in the next test.
    Mix.shell().print_app()
    Application.unload(app)
    Code.delete_path(Path.join(dir, "_build/test/lib/#{app}/ebin"))
  end

  defp output do
    receive do
      {:mix_shell, _kind, [line]} -> line <> "\n" <> output()
    after
      0 -> ""
    end
  end
end
