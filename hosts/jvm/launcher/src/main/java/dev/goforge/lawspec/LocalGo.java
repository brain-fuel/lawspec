package dev.goforge.lawspec;

import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.DirectoryNotEmptyException;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.DigestInputStream;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Enumeration;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.stream.Stream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

/**
 * The fallback for a platform that has no platform jar: the launcher builds the Go host
 * ({@code goforge.dev/lawspec/cmd/lawspec}) locally and runs that.
 *
 * <p>
 * The Go toolchain is pinned by {@code tools/go-toolchain.json}, which the launcher jar carries as
 * {@code go-toolchain.json}: {@code {"version": "go1.x.y", "files": {"<goos>-<goarch>": {"url":
 * ..., "sha256": ...}}}. A {@code go} on the {@code PATH} is used when its version is at least the
 * pinned one; otherwise the pinned archive for this platform is downloaded, its SHA-256 verified
 * and unpacked into the cache. {@code go install -trimpath goforge.dev/lawspec/cmd/lawspec@v<version>}
 * then builds the host into the cache, once per LawSpec version; {@code GOFLAGS}, {@code GOPROXY}
 * and the rest of the environment apply as usual. The first build says so on standard error.
 *
 * <p>
 * The selection, version comparison and digest checks here are pure and unit-tested; running
 * {@code go} and downloading are not.
 */
final class LocalGo
{
  /** The module path of the Go host's command. */
  static final String COMMAND = "goforge.dev/lawspec/cmd/lawspec";

  private static final String PIN = "go-toolchain.json";

  /** One pinned Go archive: where it is and the SHA-256 it must have. */
  record Archive(String url, String sha256)
  {
  }

  /** The Go toolchain pin: the version and each platform's archive. */
  record Toolchain(String version, Map<String, Archive> files)
  {
  }

  /** What to run {@code go} from: the one on the {@code PATH}, or a pinned archive. */
  record Choice(boolean onPath, Archive archive)
  {
  }

  private LocalGo()
  {
  }

  /**
   * Parses the toolchain pin.
   *
   * @param json the text of {@code go-toolchain.json}
   * @return the pin
   * @throws LawSpecException if it does not have the pin's shape
   */
  static Toolchain parseToolchain(String json)
  {
    Object root = new Json(json).parse();
    if (!(root instanceof Map<?, ?> top) || !(top.get("version") instanceof String version)
        || !(top.get("files") instanceof Map<?, ?> files))
    {
      throw new LawSpecException(
          "The Go toolchain pin must be {\"version\": ..., \"files\": {...}}.");
    }
    Map<String, Archive> archives = new LinkedHashMap<>();
    for (Map.Entry<?, ?> entry : files.entrySet())
    {
      if (!(entry.getValue() instanceof Map<?, ?> file) || !(file.get("url") instanceof String url)
          || !(file.get("sha256") instanceof String sha256))
      {
        throw new LawSpecException(
            "The Go toolchain pin's entry " + entry.getKey() + " needs a url and a sha256.");
      }
      archives.put((String) entry.getKey(), new Archive(url, sha256));
    }
    return new Toolchain(version, Map.copyOf(archives));
  }

  /**
   * Reads the pin the launcher jar carries.
   *
   * @return the pin
   */
  static Toolchain pinned()
  {
    try (InputStream in = LocalGo.class.getResourceAsStream(PIN))
    {
      if (in == null)
      {
        throw new LawSpecException("The LawSpec launcher jar has no " + PIN + ".");
      }
      return parseToolchain(new String(in.readAllBytes(), StandardCharsets.UTF_8));
    }
    catch (IOException e)
    {
      throw new LawSpecException("Cannot read " + PIN + ": " + e.getMessage(), e);
    }
  }

  /**
   * Returns the numeric components of a Go version: {@code go1.25.3} is {@code [1, 25, 3]}, and a
   * release candidate such as {@code go1.26rc1} is {@code [1, 26]}.
   *
   * @param version a Go version, with or without the {@code go} prefix
   * @return its numeric components
   */
  static int[] versionNumbers(String version)
  {
    String text = version.startsWith("go") ? version.substring(2) : version;
    List<Integer> numbers = new ArrayList<>();
    for (String part : text.split("\\."))
    {
      int end = 0;
      while (end < part.length() && Character.isDigit(part.charAt(end)))
      {
        end++;
      }
      if (end == 0)
      {
        break;
      }
      numbers.add(Integer.parseInt(part.substring(0, end)));
      if (end < part.length())
      {
        break;
      }
    }
    return numbers.stream().mapToInt(Integer::intValue).toArray();
  }

  /**
   * Compares two Go versions by their numeric components.
   *
   * @param a a Go version
   * @param b another
   * @return negative, zero or positive as {@code a} is older than, the same as or newer than
   *         {@code b}
   */
  static int compareVersions(String a, String b)
  {
    int[] left = versionNumbers(a);
    int[] right = versionNumbers(b);
    for (int i = 0; i < Math.max(left.length, right.length); i++)
    {
      int order = Integer.compare(i < left.length ? left[i] : 0, i < right.length ? right[i] : 0);
      if (order != 0)
      {
        return order;
      }
    }
    return 0;
  }

  /**
   * Reads the version from the output of {@code go version}.
   *
   * @param output for example {@code go version go1.25.0 darwin/arm64}
   * @return the version, for example {@code go1.25.0}, or empty if the output is not that
   */
  static Optional<String> versionOf(String output)
  {
    String[] words = output.trim().split("\\s+");
    return words.length >= 3 && words[0].equals("go") && words[1].equals("version")
        && words[2].startsWith("go") ? Optional.of(words[2]) : Optional.empty();
  }

  /**
   * Chooses where {@code go} comes from.
   *
   * @param pin the toolchain pin
   * @param target the {@code GOOS-GOARCH} pair of this machine
   * @param onPath the version of the {@code go} on the {@code PATH}, if there is one
   * @return the {@code PATH} one when it is at least the pinned version, else the pinned archive
   * @throws LawSpecException if a download is needed and the pin has no archive for the target
   */
  static Choice select(Toolchain pin, String target, Optional<String> onPath)
  {
    if (onPath.isPresent() && compareVersions(onPath.get(), pin.version()) >= 0)
    {
      return new Choice(true, null);
    }
    Archive archive = pin.files().get(target);
    if (archive == null)
    {
      throw new LawSpecException("LawSpec ships no platform jar for " + target + ". Building its"
          + " Go host needs Go " + pin.version() + " or newer on the PATH"
          + onPath.map(version -> " (found " + version + ")").orElse("")
          + ", and the pinned toolchain list has no download for " + target + ".");
    }
    return new Choice(false, archive);
  }

  /**
   * Returns the SHA-256 of a file.
   *
   * @param file the file
   * @return its digest in lower-case hex
   * @throws IOException if it cannot be read
   */
  static String sha256(Path file) throws IOException
  {
    MessageDigest digest = digest();
    try (InputStream in = new DigestInputStream(Files.newInputStream(file), digest))
    {
      in.transferTo(java.io.OutputStream.nullOutputStream());
    }
    return HexFormat.of().formatHex(digest.digest());
  }

  /**
   * Checks a file against the SHA-256 the pin records.
   *
   * @param file the downloaded file
   * @param expected the digest the pin records, in hex
   * @throws LawSpecException if the digest differs
   * @throws IOException if the file cannot be read
   */
  static void verify(Path file, String expected) throws IOException
  {
    String actual = sha256(file);
    if (!actual.equalsIgnoreCase(expected))
    {
      throw new LawSpecException("The downloaded Go toolchain " + file.getFileName()
          + " does not match the pinned SHA-256: it is " + actual + ", expected " + expected + ".");
    }
  }

  /**
   * Returns where the locally built Go host is cached.
   *
   * @param cache the launcher cache directory
   * @param version the LawSpec version
   * @param target the {@code GOOS-GOARCH} pair
   * @return the directory holding the executable
   */
  static Path hostDirectory(Path cache, String version, String target)
  {
    return cache.resolve("local").resolve(version).resolve(target);
  }

  /**
   * Returns where a pinned Go archive is unpacked.
   *
   * @param cache the launcher cache directory
   * @param goVersion the pinned Go version
   * @param target the {@code GOOS-GOARCH} pair
   * @return the directory holding {@code go/}
   */
  static Path toolchainDirectory(Path cache, String goVersion, String target)
  {
    return cache.resolve("go").resolve(goVersion).resolve(target);
  }

  /**
   * Returns the locally built Go host for this LawSpec version, building it first if need be.
   *
   * @param cache the launcher cache directory
   * @param version the LawSpec version to build
   * @return the executable
   * @throws LawSpecException if Go cannot be found or fetched, or the build fails
   */
  static Path ensure(Path cache, String version)
  {
    String osName = System.getProperty("os.name", "");
    String osArch = System.getProperty("os.arch", "");
    String target = Platform.goTarget(osName, osArch).orElseThrow(() -> new LawSpecException(
        "Go does not support " + osName + " on " + osArch + ", so LawSpec cannot be built there."));
    Path directory = hostDirectory(cache, version, target);
    Path binary = directory.resolve(Platform.executable(target));
    if (Files.isRegularFile(binary))
    {
      return binary;
    }
    if (version.endsWith("-SNAPSHOT"))
    {
      throw new LawSpecException("LawSpec " + version + " is not a release, so there is no"
          + " published Go host to build for " + target + ".");
    }
    try
    {
      Toolchain pin = pinned();
      Choice choice = select(pin, target, goOnPath());
      String go = choice.onPath() ? "go" : fetch(cache, pin, target, choice.archive()).toString();
      Files.createDirectories(directory.getParent());
      Path partial = Files.createTempDirectory(directory.getParent(), "build");
      try
      {
        build(go, partial, version);
        try
        {
          move(partial, directory);
        }
        catch (FileAlreadyExistsException | DirectoryNotEmptyException e)
        {
          // Another run built it first.
        }
      }
      finally
      {
        deleteTree(partial);
      }
      System.err.println("lawspec: there is no LawSpec platform jar for " + target
          + ", so the Go host was built locally with " + (choice.onPath() ? "the go on the PATH"
              : pin.version()) + " and cached in " + directory + ". This is said once.");
      return binary;
    }
    catch (IOException e)
    {
      throw new LawSpecException("Cannot build the Go host for " + target + ": " + e.getMessage(),
          e);
    }
  }

  private static Optional<String> goOnPath()
  {
    try
    {
      Process process = new ProcessBuilder("go", "version").redirectErrorStream(true).start();
      String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
      return process.waitFor() == 0 ? versionOf(output) : Optional.empty();
    }
    catch (IOException e)
    {
      return Optional.empty();
    }
    catch (InterruptedException e)
    {
      Thread.currentThread().interrupt();
      return Optional.empty();
    }
  }

  // Downloads and unpacks the pinned archive once; returns its go executable.
  private static Path fetch(Path cache, Toolchain pin, String target, Archive archive)
      throws IOException
  {
    Path root = toolchainDirectory(cache, pin.version(), target);
    Path go = root.resolve("go").resolve("bin").resolve(target.startsWith("windows") ? "go.exe"
        : "go");
    if (Files.isRegularFile(go))
    {
      return go;
    }
    Files.createDirectories(root.getParent());
    Path partial = Files.createTempDirectory(root.getParent(), "fetch");
    try
    {
      String name = archive.url().substring(archive.url().lastIndexOf('/') + 1);
      Path file = partial.resolve(name);
      HttpClient client = HttpClient.newBuilder().followRedirects(HttpClient.Redirect.NORMAL)
          .build();
      HttpResponse<Path> response = client.send(
          HttpRequest.newBuilder(URI.create(archive.url())).build(),
          HttpResponse.BodyHandlers.ofFile(file));
      if (response.statusCode() != 200)
      {
        throw new LawSpecException(
            "Downloading " + archive.url() + " failed with HTTP " + response.statusCode() + ".");
      }
      verify(file, archive.sha256());
      Path unpacked = partial.resolve("unpacked");
      Files.createDirectories(unpacked);
      if (name.endsWith(".zip"))
      {
        unzip(file, unpacked);
      }
      else
      {
        untar(file, unpacked);
      }
      try
      {
        move(unpacked, root);
      }
      catch (FileAlreadyExistsException | DirectoryNotEmptyException e)
      {
        // Another run unpacked it first.
      }
      return go;
    }
    catch (InterruptedException e)
    {
      Thread.currentThread().interrupt();
      throw new LawSpecException("Interrupted while downloading the Go toolchain", e);
    }
    finally
    {
      deleteTree(partial);
    }
  }

  private static void unzip(Path file, Path directory) throws IOException
  {
    try (ZipFile zip = new ZipFile(file.toFile()))
    {
      for (Enumeration<? extends ZipEntry> entries = zip.entries(); entries.hasMoreElements();)
      {
        ZipEntry entry = entries.nextElement();
        Path target = directory.resolve(entry.getName()).normalize();
        if (!target.startsWith(directory))
        {
          throw new LawSpecException("Unsafe entry in " + file + ": " + entry.getName());
        }
        if (entry.isDirectory())
        {
          Files.createDirectories(target);
          continue;
        }
        Files.createDirectories(target.getParent());
        try (InputStream in = zip.getInputStream(entry))
        {
          Files.copy(in, target);
        }
      }
    }
  }

  // The platforms that build locally are Unix-like, and tar(1) is there.
  private static void untar(Path file, Path directory) throws IOException
  {
    Process process = new ProcessBuilder("tar", "-xzf", file.toString(), "-C", directory.toString())
        .redirectErrorStream(true).start();
    String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
    try
    {
      if (process.waitFor() != 0)
      {
        throw new LawSpecException("Cannot unpack " + file + ": " + output.trim());
      }
    }
    catch (InterruptedException e)
    {
      Thread.currentThread().interrupt();
      throw new LawSpecException("Interrupted while unpacking the Go toolchain", e);
    }
  }

  private static void build(String go, Path output, String version) throws IOException
  {
    ProcessBuilder builder = new ProcessBuilder(go, "install", "-trimpath",
        COMMAND + "@v" + version).redirectErrorStream(true);
    builder.environment().put("GOBIN", output.toString());
    builder.environment().put("CGO_ENABLED", "0");
    builder.environment().put("GOTOOLCHAIN", "local");
    Process process = builder.start();
    // Go reports on standard output and error; neither may reach lawspec's own standard output.
    process.getInputStream().transferTo(System.err);
    try
    {
      if (process.waitFor() != 0)
      {
        throw new LawSpecException("go install " + COMMAND + "@v" + version + " failed.");
      }
    }
    catch (InterruptedException e)
    {
      Thread.currentThread().interrupt();
      throw new LawSpecException("Interrupted while building the Go host", e);
    }
  }

  private static void move(Path from, Path to) throws IOException
  {
    try
    {
      Files.move(from, to, StandardCopyOption.ATOMIC_MOVE);
    }
    catch (AtomicMoveNotSupportedException e)
    {
      Files.move(from, to);
    }
  }

  private static void deleteTree(Path root) throws IOException
  {
    if (!Files.exists(root))
    {
      return;
    }
    try (Stream<Path> paths = Files.walk(root))
    {
      for (Path path : (Iterable<Path>) paths.sorted(Comparator.reverseOrder())::iterator)
      {
        Files.deleteIfExists(path);
      }
    }
  }

  private static MessageDigest digest()
  {
    try
    {
      return MessageDigest.getInstance("SHA-256");
    }
    catch (NoSuchAlgorithmException e)
    {
      throw new IllegalStateException(e);
    }
  }

  // A JSON reader for the toolchain pin: objects, arrays, strings, numbers, booleans and null.
  private static final class Json
  {
    private final String text;
    private int position;

    Json(String text)
    {
      this.text = text;
    }

    Object parse()
    {
      Object value = value();
      skip();
      if (position != text.length())
      {
        throw error("trailing text");
      }
      return value;
    }

    private LawSpecException error(String message)
    {
      return new LawSpecException("The Go toolchain pin is not JSON: " + message + " at "
          + position + ".");
    }

    private void skip()
    {
      while (position < text.length() && Character.isWhitespace(text.charAt(position)))
      {
        position++;
      }
    }

    private char next()
    {
      skip();
      if (position >= text.length())
      {
        throw error("unexpected end");
      }
      return text.charAt(position);
    }

    private void expect(char c)
    {
      if (next() != c)
      {
        throw error("expected " + c);
      }
      position++;
    }

    private Object value()
    {
      char c = next();
      if (c == '{')
      {
        position++;
        Map<String, Object> map = new LinkedHashMap<>();
        if (next() == '}')
        {
          position++;
          return map;
        }
        do
        {
          String key = string();
          expect(':');
          map.put(key, value());
        }
        while (separated('}'));
        return map;
      }
      if (c == '[')
      {
        position++;
        List<Object> list = new ArrayList<>();
        if (next() == ']')
        {
          position++;
          return list;
        }
        do
        {
          list.add(value());
        }
        while (separated(']'));
        return list;
      }
      if (c == '"')
      {
        return string();
      }
      int start = position;
      while (position < text.length() && "{}[],: \t\r\n".indexOf(text.charAt(position)) < 0)
      {
        position++;
      }
      String word = text.substring(start, position);
      switch (word)
      {
        case "true":
          return Boolean.TRUE;
        case "false":
          return Boolean.FALSE;
        case "null":
          return null;
        default:
          try
          {
            return Double.valueOf(word);
          }
          catch (NumberFormatException e)
          {
            throw error("bad value " + word);
          }
      }
    }

    // After a member: true for a comma, false for the closing bracket.
    private boolean separated(char close)
    {
      char c = next();
      position++;
      if (c == ',')
      {
        return true;
      }
      if (c == close)
      {
        return false;
      }
      throw error("expected , or " + close);
    }

    private String string()
    {
      expect('"');
      StringBuilder out = new StringBuilder();
      while (position < text.length())
      {
        char c = text.charAt(position++);
        if (c == '"')
        {
          return out.toString();
        }
        if (c != '\\')
        {
          out.append(c);
          continue;
        }
        char escaped = position < text.length() ? text.charAt(position++) : '\\';
        switch (escaped)
        {
          case 'n':
            out.append('\n');
            break;
          case 't':
            out.append('\t');
            break;
          case 'r':
            out.append('\r');
            break;
          case 'b':
            out.append('\b');
            break;
          case 'f':
            out.append('\f');
            break;
          case 'u':
            out.append((char) Integer.parseInt(text.substring(position, position + 4), 16));
            position += 4;
            break;
          default:
            out.append(escaped);
        }
      }
      throw error("unterminated string");
    }
  }
}
