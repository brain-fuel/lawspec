package dev.goforge.lawspec;

import java.util.Locale;
import java.util.Optional;

/**
 * The platforms LawSpec ships a binary for, named as the platform artifacts are:
 * {@code darwin-arm64}, {@code darwin-x64}, {@code linux-arm64}, {@code linux-x64},
 * {@code windows-x64} and {@code windows-arm64}. Anywhere else the launcher builds the Go host
 * locally ({@link LocalGo}).
 */
public final class Platform
{
  private Platform()
  {
  }

  /**
   * Returns this JVM's platform.
   *
   * @return the platform name, for example {@code darwin-arm64}
   * @throws LawSpecException if LawSpec ships no binary for this operating system or architecture
   */
  public static String current()
  {
    return of(System.getProperty("os.name", ""), System.getProperty("os.arch", ""));
  }

  /**
   * Returns whether LawSpec ships a platform jar for this JVM's operating system and architecture.
   *
   * @return whether there is a {@code lawspec-<platform>} jar
   */
  public static boolean isShipped()
  {
    return shipped(System.getProperty("os.name", ""), System.getProperty("os.arch", ""))
        .isPresent();
  }

  /**
   * Returns the platform of an operating system and architecture as the JVM names them.
   *
   * @param osName the {@code os.name} system property
   * @param osArch the {@code os.arch} system property
   * @return the platform name
   * @throws LawSpecException if LawSpec ships no binary for them
   */
  public static String of(String osName, String osArch)
  {
    return shipped(osName, osArch).orElseThrow(() -> new LawSpecException(
        "LawSpec ships no platform jar for " + osName + " on " + osArch
            + "; it ships macOS, Linux and Windows jars for arm64 and x64, and builds the Go host"
            + " locally elsewhere."));
  }

  /**
   * Returns the platform of an operating system and architecture, when LawSpec ships a jar for it.
   *
   * @param osName the {@code os.name} system property
   * @param osArch the {@code os.arch} system property
   * @return the platform name, or empty if there is no jar
   */
  public static Optional<String> shipped(String osName, String osArch)
  {
    String os = operatingSystem(osName);
    String arch = architecture(osArch);
    if (os == null || arch == null
        || !(os.equals("darwin") || os.equals("linux") || os.equals("windows")))
    {
      return Optional.empty();
    }
    return Optional.of(os + "-" + arch);
  }

  /**
   * Returns the Go {@code GOOS-GOARCH} pair of an operating system and architecture, the key of the
   * Go toolchain pin's files, when Go supports it.
   *
   * @param osName the {@code os.name} system property
   * @param osArch the {@code os.arch} system property
   * @return the pair, for example {@code freebsd-amd64}, or empty if it is not a Go target
   */
  public static Optional<String> goTarget(String osName, String osArch)
  {
    String os = operatingSystem(osName);
    String arch = goArchitecture(osArch);
    return os == null || arch == null ? Optional.empty() : Optional.of(os + "-" + arch);
  }

  /**
   * Returns whether a platform name is a Windows platform.
   *
   * @param platform a platform name, or a {@code GOOS-GOARCH} pair
   * @return whether it names Windows
   */
  public static boolean isWindows(String platform)
  {
    return platform.startsWith("windows-");
  }

  /**
   * Returns the file name of the {@code lawspec} executable on a platform.
   *
   * @param platform a platform name, or a {@code GOOS-GOARCH} pair
   * @return {@code lawspec.exe} on Windows, {@code lawspec} elsewhere
   */
  public static String executable(String platform)
  {
    return isWindows(platform) ? "lawspec.exe" : "lawspec";
  }

  // The operating system as Go and the platform names spell it, or null if it is unknown.
  private static String operatingSystem(String osName)
  {
    String name = osName.toLowerCase(Locale.ROOT);
    if (name.startsWith("mac") || name.startsWith("darwin"))
    {
      return "darwin";
    }
    if (name.startsWith("windows"))
    {
      return "windows";
    }
    if (name.startsWith("linux"))
    {
      return "linux";
    }
    for (String bsd : new String[] {"freebsd", "openbsd", "netbsd"})
    {
      if (name.startsWith(bsd))
      {
        return bsd;
      }
    }
    return null;
  }

  private static String architecture(String osArch)
  {
    switch (osArch.toLowerCase(Locale.ROOT))
    {
      case "aarch64":
      case "arm64":
        return "arm64";
      case "amd64":
      case "x86_64":
        return "x64";
      default:
        return null;
    }
  }

  private static String goArchitecture(String osArch)
  {
    switch (osArch.toLowerCase(Locale.ROOT))
    {
      case "aarch64":
      case "arm64":
        return "arm64";
      case "amd64":
      case "x86_64":
        return "amd64";
      case "riscv64":
        return "riscv64";
      case "ppc64le":
        return "ppc64le";
      case "s390x":
        return "s390x";
      case "loongarch64":
        return "loong64";
      default:
        return null;
    }
  }
}
