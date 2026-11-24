package dev.goforge.lawspec;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Optional;
import java.util.function.UnaryOperator;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

class LocalGoTest
{
  private static final String PIN = """
      {"version": "go1.25.3", "files": {
        "freebsd-amd64": {"url": "https://go.dev/dl/go1.25.3.freebsd-amd64.tar.gz", "sha256": "ab12"},
        "linux-riscv64": {"url": "https://go.dev/dl/go1.25.3.linux-riscv64.tar.gz", "sha256": "cd34"}
      }}
      """;

  @TempDir
  Path scratch;

  /**
   * The pin has the shape tools/go-toolchain.json documents, and anything else is refused with a
   * message, so a malformed pin never selects a toolchain. ref:REQ-jvm-host
   */
  @Test
  void readsTheToolchainPin()
  {
    LocalGo.Toolchain pin = LocalGo.parseToolchain(PIN);
    assertEquals("go1.25.3", pin.version());
    assertEquals(2, pin.files().size());
    assertEquals(new LocalGo.Archive("https://go.dev/dl/go1.25.3.freebsd-amd64.tar.gz", "ab12"),
        pin.files().get("freebsd-amd64"));
    assertEquals(0, LocalGo.parseToolchain("{\"version\": \"go1.25.0\", \"files\": {}}").files().size());
    assertThrows(LawSpecException.class, () -> LocalGo.parseToolchain("{\"files\": {}}"));
    assertThrows(LawSpecException.class,
        () -> LocalGo.parseToolchain("{\"version\": \"go1.25.0\", \"files\": {\"a-b\": {}}}"));
    assertThrows(LawSpecException.class, () -> LocalGo.parseToolchain("{\"version\": "));
    assertThrows(LawSpecException.class, () -> LocalGo.parseToolchain("[] x"));
  }

  /**
   * The pin the launcher jar carries parses. ref:REQ-jvm-host
   */
  @Test
  void theBundledPinParses()
  {
    assertTrue(LocalGo.pinned().version().startsWith("go1."));
  }

  /**
   * Go versions compare by number, not text, so go1.9 is older than go1.25, and a release
   * candidate counts as its release's numbers. ref:REQ-jvm-host
   */
  @Test
  void comparesGoVersions()
  {
    assertArrayEquals(new int[] {1, 25, 3}, LocalGo.versionNumbers("go1.25.3"));
    assertArrayEquals(new int[] {1, 26}, LocalGo.versionNumbers("go1.26rc1"));
    assertTrue(LocalGo.compareVersions("go1.25.3", "go1.25.3") == 0);
    assertTrue(LocalGo.compareVersions("go1.25", "go1.25.0") == 0);
    assertTrue(LocalGo.compareVersions("go1.9", "go1.25.0") < 0);
    assertTrue(LocalGo.compareVersions("go1.26.1", "go1.25.9") > 0);
    assertEquals(Optional.of("go1.25.0"), LocalGo.versionOf("go version go1.25.0 darwin/arm64\n"));
    assertEquals(Optional.empty(), LocalGo.versionOf("command not found"));
  }

  /**
   * A go on the PATH is used when it is at least the pinned version; otherwise the pinned archive
   * for this target is, and a target the pin has no archive for is an error naming what is needed.
   * ref:REQ-jvm-host
   */
  @Test
  void choosesWhereGoComesFrom()
  {
    LocalGo.Toolchain pin = LocalGo.parseToolchain(PIN);
    assertTrue(LocalGo.select(pin, "freebsd-amd64", Optional.of("go1.25.3")).onPath());
    assertTrue(LocalGo.select(pin, "freebsd-amd64", Optional.of("go1.26.0")).onPath());
    assertTrue(LocalGo.select(pin, "netbsd-arm64", Optional.of("go1.26.0")).onPath());
    LocalGo.Choice older = LocalGo.select(pin, "freebsd-amd64", Optional.of("go1.24.9"));
    assertFalse(older.onPath());
    assertEquals("ab12", older.archive().sha256());
    assertEquals("cd34", LocalGo.select(pin, "linux-riscv64", Optional.empty()).archive().sha256());
    LawSpecException failure = assertThrows(LawSpecException.class,
        () -> LocalGo.select(pin, "netbsd-arm64", Optional.of("go1.24.9")));
    assertTrue(failure.getMessage().contains("go1.25.3") && failure.getMessage().contains("go1.24.9"),
        failure.getMessage());
  }

  /**
   * A downloaded archive whose SHA-256 differs from the pin's is refused. ref:REQ-jvm-host
   */
  @Test
  void verifiesTheArchiveDigest() throws IOException
  {
    Path file = scratch.resolve("go.tar.gz");
    Files.write(file, "abc".getBytes(StandardCharsets.UTF_8));
    String abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    assertEquals(abc, LocalGo.sha256(file));
    LocalGo.verify(file, abc);
    LocalGo.verify(file, abc.toUpperCase());
    LawSpecException failure =
        assertThrows(LawSpecException.class, () -> LocalGo.verify(file, "00" + abc.substring(2)));
    assertTrue(failure.getMessage().contains(abc), failure.getMessage());
  }

  /**
   * The locally built host is cached per LawSpec version and target, and a pinned toolchain per Go
   * version and target. ref:REQ-jvm-host
   */
  @Test
  void cachesPerVersion()
  {
    assertEquals(Path.of("c", "local", "0.36.3", "freebsd-amd64"),
        LocalGo.hostDirectory(Path.of("c"), "0.36.3", "freebsd-amd64"));
    assertEquals(Path.of("c", "go", "go1.25.3", "freebsd-amd64"),
        LocalGo.toolchainDirectory(Path.of("c"), "go1.25.3", "freebsd-amd64"));
  }

  /**
   * The default cache directory follows each system's convention, and on Windows lives under
   * %LOCALAPPDATA% in a short path (a Windows path is limited to 260 characters).
   * ref:REQ-jvm-host
   */
  @Test
  void computesTheCacheDirectory()
  {
    UnaryOperator<String> none = name -> null;
    assertEquals(List.of("C:\\Users\\Ann\\AppData\\Local", "lawspec", "jvm"),
        Installation.cacheParts("Windows 11",
            name -> name.equals("LOCALAPPDATA") ? "C:\\Users\\Ann\\AppData\\Local" : null,
            "C:\\Users\\Ann"));
    assertEquals(List.of("C:\\Users\\Ann", "AppData", "Local", "lawspec", "jvm"),
        Installation.cacheParts("Windows 10", none, "C:\\Users\\Ann"));
    assertEquals(List.of("/Users/ann", "Library", "Caches", "lawspec", "jvm"),
        Installation.cacheParts("Mac OS X", none, "/Users/ann"));
    assertEquals(List.of("/home/ann", ".cache", "lawspec", "jvm"),
        Installation.cacheParts("Linux", none, "/home/ann"));
    assertEquals(List.of("/x", "lawspec", "jvm"), Installation.cacheParts("Linux",
        name -> name.equals("XDG_CACHE_HOME") ? "/x" : null, "/home/ann"));
    String longest = String.join("\\", "C:\\Users\\AnnaMariaLongname\\AppData\\Local", "lawspec",
        "jvm", "native", "0".repeat(64), "lawspec.exe");
    assertTrue(longest.length() < 200, "the unpacked binary path stays well under MAX_PATH");
  }
}
