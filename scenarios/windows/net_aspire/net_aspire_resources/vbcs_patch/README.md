# Patched VBCSCompiler.dll (experiment only)

Used by `net_aspire:vbcs_patch=1` (`VBCSCompiler.dll`), `net_aspire:vbcs_patch=2` (`VBCSCompiler.pooled.dll`) and the
unpatched control `net_aspire:vbcs_patch=3` (`VBCSCompiler.rebuilt.dll`, see the end). Rebuilt from the Roslyn sources of .NET SDK 11.0.100
(Roslyn `5.12.0-1.26529.118`, dotnet/dotnet commit `297acf930fb0f5c07fd4e51d78e521b4ad2e5d1f`,
`src/roslyn/src/Compilers/Server/VBCSCompiler` + `src/roslyn/src/Compilers/Shared`), compiled against the SDK's own
`Microsoft.CodeAnalysis*.dll`, public-signed with the original public key and carrying the same `CommitHashAttribute`,
so the SDK's Csc task accepts it as its compiler server.

Single change, in `BuildRequest.ReadAsync` (`src/Compilers/Shared/BuildProtocol.cs`): read the whole request into
memory before parsing it, as `BuildResponse.ReadAsync` already does. The original parses with a `BinaryReader` directly
on the server's asynchronous named pipe. On Windows every synchronous read on an asynchronous pipe is
`ReadAsync(...).GetAwaiter().GetResult()`, whose completion needs a free thread pool thread, and `BinaryReader` reads
each string length byte by byte, so one request costs hundreds of sync-over-async reads and stalls when the thread pool
is busy with concurrent compilations. On Unix the pipe is a socket and synchronous reads do not use the thread pool.

The file is IL only (no ReadyToRun), so the first build after it is swapped in JITs the server. Only valid for SDK
11.0.100; the run script refuses to apply it to any other Roslyn build.

```diff
-            // Parse the request into the Request data structure.
-            using var reader = new BinaryReader(inStream, Encoding.Unicode, leaveOpen: true);
+            var requestBuffer = new byte[length];
+            await ReadAllAsync(inStream, requestBuffer, length, cancellationToken).ConfigureAwait(false);
+
+            // Parse the request into the Request data structure.
+            using var reader = new BinaryReader(new MemoryStream(requestBuffer), Encoding.Unicode);
```

SHA256: `FDC7F316FA9FA23A7189E6B7CE78BDD308C268D89512E9EDB265474C179C8E24`

`VBCSCompiler.pooled.dll` is the same change with the buffer rented from `ArrayPool<byte>.Shared` and returned after
parsing, because about half of the requests of an Aspire build are larger than 85,000 bytes and `new byte[length]`
puts them on the large object heap. Informational version `…-readrequestpooled`.

SHA256: `15327AC0A5EE9A083216765EA3011AE61AE05D11B138B793A8DE0FA23D7F2348`

`VBCSCompiler.rebuilt.dll` (`net_aspire:vbcs_patch=3`) is the control: the same sources, project and build **without**
the change (informational version `…-rebuilt`). The SDK's own file is ReadyToRun and built by the official toolset, the
patched files are IL only and built locally, so comparing original vs patched measures the fix plus the rebuild;
rebuilt vs patched measures the fix alone, original vs rebuilt the rebuild alone.

SHA256: `A4506E4CEB9C2D757309CEA94E8F6B3BFA7F25E16D854EEA9BB82C819FECD644`
## fsopt variants (net_aspire:vbcs_patch=4 and 5)

The pooled request-read fix plus fewer file-system calls per compilation, from the same SDK 11.0.100 sources
(prototype, local Roslyn branch; ETW showed ~16 ms of kernel file-system CPU per compilation on Windows, mostly two
attribute queries per reference):

- `VBCSCompiler.fsopt.dll` (`vbcs_patch=4`), SHA256 `D01E57E92800A33214DFF8F22F3B53677305141EB504491428667D7E47B6DCE1`:
  - one attribute query per reference (`FileInfo`) for the existence check and the metadata-cache key instead of two;
  - reference timestamps under the SDK's `packs` and the NuGet global packages folder cached across compilations,
    revalidated by one timestamp query per directory and compilation (disable with
    `net_aspire:build_env=RoslynServerReferenceTimestampCache=0`, read by the server at startup);
  - analyzer MVIDs for the consistency check cached by path, timestamp and length.
- `VBCSCompiler.fsopta.dll` (`vbcs_patch=5`), SHA256 `555759FE547AE8904DD9068E8FA8EC0E5572A61F3E2B255F4587C17DEA6BB80D`:
  only the single attribute query per reference.

Changes inside Microsoft.CodeAnalysis.dll (analyzer type maps read twice per analyzer) cannot be swapped in here.
