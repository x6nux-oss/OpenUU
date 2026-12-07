namespace OpenUU.Shared;

public static class UpdaterVersionSelfTest
{
    public static int Run()
    {
        var failures = new List<string>();
        void Check(string name, bool ok)
        {
            if (!ok) failures.Add(name);
        }

        Check("stable-tag-empty", AppVersion.BuildTagOf("0.9.0") == "");
        Check("beta-increment", AppVersion.IsNewerForChannel(
            "0.8.3-exp.1", "exp.1", "v0.8.3-exp.2", UpdateChannel.Beta));
        Check("beta-to-stable", AppVersion.IsNewerForChannel(
            "0.8.3-exp.2", "exp.2", "v0.8.3", UpdateChannel.Stable));
        Check("same-beta", !AppVersion.IsNewerForChannel(
            "0.8.3-exp.2", "exp.2", "v0.8.3-exp.2", UpdateChannel.Beta));
        Check("dev-tag", AppVersion.IsDevTag("dev-20261207123059"));
        Check("dev-bad-tag", !AppVersion.IsDevTag("dev-2026120712305"));
        Check("dev-increment", AppVersion.IsNewerForChannel(
            "0.8.3", "dev-20261207123059", "dev-20261207123100", UpdateChannel.Dev));
        Check("dev-downgrade", !AppVersion.IsNewerForChannel(
            "0.8.3", "dev-20261207123100", "dev-20261207123059", UpdateChannel.Dev));

        foreach (var failure in failures)
            Console.Error.WriteLine($"FAIL {failure}");
        Console.WriteLine(failures.Count == 0
            ? "UPDATER_VERSION_TESTS PASS"
            : $"UPDATER_VERSION_TESTS FAIL {failures.Count}");
        return failures.Count == 0 ? 0 : 1;
    }
}
