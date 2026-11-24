package dev.goforge.lawspec;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.Optional;
import org.junit.jupiter.api.Test;

class PlatformTest
{
  /**
   * The operating system and architecture names map to the platform names of the
   * {@code lawspec-<platform>} artifacts, so the launcher picks the right jar.
   * ref:REQ-jvm-host ref:DEC-maven-central-coordinates
   */
  @Test
  void namesThePlatformsAsTheArtifactsDo()
  {
    assertEquals("darwin-arm64", Platform.of("Mac OS X", "aarch64"));
    assertEquals("darwin-x64", Platform.of("Mac OS X", "x86_64"));
    assertEquals("linux-arm64", Platform.of("Linux", "aarch64"));
    assertEquals("linux-x64", Platform.of("Linux", "amd64"));
    assertEquals("windows-x64", Platform.of("Windows 11", "amd64"));
    assertEquals("windows-x64", Platform.of("Windows Server 2022", "x86_64"));
    assertEquals("windows-arm64", Platform.of("Windows 11", "aarch64"));
    assertEquals("windows-arm64", Platform.of("Windows 10", "arm64"));
  }

  /**
   * A platform without an artifact is refused by {@code of} rather than guessed, so the launcher
   * never runs a binary built for another system; {@code shipped} says so without throwing, and
   * the launcher then builds the Go host locally. ref:REQ-jvm-host
   * ref:DEC-maven-central-coordinates
   */
  @Test
  void refusesPlatformsWithoutAJar()
  {
    assertThrows(LawSpecException.class, () -> Platform.of("Linux", "riscv64"));
    assertThrows(LawSpecException.class, () -> Platform.of("FreeBSD", "amd64"));
    assertThrows(LawSpecException.class, () -> Platform.of("Windows 11", "x86"));
    assertEquals(Optional.empty(), Platform.shipped("FreeBSD", "amd64"));
    assertEquals(Optional.empty(), Platform.shipped("Linux", "ppc64le"));
    assertEquals(Optional.of("linux-x64"), Platform.shipped("Linux", "amd64"));
  }

  /**
   * The Go toolchain pin is keyed by Go's own GOOS-GOARCH names, which differ from the jars'
   * (amd64, not x64), and the executable is lawspec.exe on Windows only.
   * ref:REQ-jvm-host
   */
  @Test
  void namesGoTargets()
  {
    assertEquals(Optional.of("freebsd-amd64"), Platform.goTarget("FreeBSD", "amd64"));
    assertEquals(Optional.of("linux-riscv64"), Platform.goTarget("Linux", "riscv64"));
    assertEquals(Optional.of("linux-ppc64le"), Platform.goTarget("Linux", "ppc64le"));
    assertEquals(Optional.of("linux-amd64"), Platform.goTarget("Linux", "x86_64"));
    assertEquals(Optional.of("windows-arm64"), Platform.goTarget("Windows 11", "aarch64"));
    assertEquals(Optional.empty(), Platform.goTarget("Solaris", "amd64"));
    assertEquals("lawspec.exe", Platform.executable("windows-x64"));
    assertEquals("lawspec.exe", Platform.executable("windows-arm64"));
    assertEquals("lawspec", Platform.executable("linux-x64"));
    assertTrue(Platform.isWindows("windows-arm64"));
    assertFalse(Platform.isWindows("darwin-arm64"));
  }
}
