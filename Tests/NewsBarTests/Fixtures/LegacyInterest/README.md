# Released v3.15.0 interest-store fixture

`v3.15.0.sqlite` is the **original** 12,288-byte SQLite file created by
NewsBar v3.15.0, not a candidate-generated JSON document.

- Released tag object: `43111e76dfffc914bff631ace7a4e5019699a4a7`
- Released commit: `a47b0dee78344ad61f22726dacb32044f0b9b7f5`
- Fixture SHA-256: `aa6a223dd33f10d5904b65df5bca7ac95ef013dccc446287a217397f716070f2`
- Original schema 1 JSON BLOB SHA-256: `e99baa6ce3bebc8fb3dd3774832c25c2367d01c29872020f2ba4e32894caa822`
- `PRAGMA integrity_check`: ok; one `interest_state` row with schema 1,
  7,367-byte payload.

Only synthetic data: reserved .example URLs, fixed synthetic epoch and reading
session, generated UUIDs, fixed observation dates, three distinct contents
(including two RSS aliases), three events, one reading session, three feedback
rules, and a synthetic legacy research artifact. No provider requests,
credentials, or real application state. The old store wrote it using its
ordinary `load()` and `reset()` methods. Generated event IDs and item timestamps
will differ if regenerated; keep this historical fixture immutable for the
regression.

## Local acceptance and reproducibility

On macOS arm64 (Apple Swift 6.3.3) the included harness was built twice with
production source from the exact released commit above and candidate
`df85453c26e0d9b8a75d72ccf215ec9e29f8f272`. It ran released generate,
candidate ordinary load and save (revision 1 to 2, adding deep-read and soft
source feedback), then released ordinary load of the same rewritten SQLite
file. All assertions passed. The separately compiled
`LegacyInterestMigrationTests` then passed against a copy of the preserved
old DB (one test, zero failures). Both runs were **isolated persistence/domain
checks**, not a full AppKit build or launch.

For the standalone harness, extract the two known commits into temporary
`old/` and `new/` directories (e.g. `git archive <commit> Sources | tar -x -C <dir>`).
Copy `LegacyHarness.swift` to their common parent. Use the original sources
and extract just the unrelated dependency declarations called by the models
(the following line ranges apply to these two exact commits; no stubs).
With the temporary parent as the working directory:

```sh
for revision in old new; do
    src="$PWD/$revision/Sources/NewsBar"
    base="$PWD/$revision"
    (
        echo 'import Foundation'
        sed -n '63,82p' "$src/Models/AppSettings.swift"
        sed -n '38,40p' "$src/Models/ResearchRecord.swift"
        sed -n '4,102p' "$src/Services/Research/ResearchCommentary.swift"
        sed -n '49,77p' "$src/Services/Research/ResearchReportParser.swift"
    ) > "$base/ExactDependencies.swift"
    if [ "$revision" = new ]; then
        swiftc -package-name NewsBar -module-name NewsBarCore \
            -emit-module -emit-library -static \
            -o "$base/libNewsBarCore.a" "$base/Sources/NewsBarCore/"*.swift
        set -- -I "$base" -L "$base" -lNewsBarCore
    else
        set --
    fi
    swiftc -swift-version 5 -package-name NewsBar -parse-as-library \
      -I "$base/Sources/CSQLite" "$@" \
      "$src/Models/NewsItem.swift" "$src/Models/NewsSource.swift" \
      "$src/Models/Localized.swift" "$src/Models/LocalInterest.swift" \
      "$src/Models/BurstResearch.swift" "$src/Models/ResearchEvidence.swift" \
      "$src/Services/Research/SourceTierCatalog.swift" \
      "$src/Services/LocalInterestStore.swift" "$src/Services/PrivateFile.swift" \
      "$src/Support/TestIsolation.swift" "$base/ExactDependencies.swift" \
      LegacyHarness.swift -o "$base/check"
done
# A fresh synthetic temporary DB only. Never point at installed app data.
mkdir -p fixture
TZ=UTC ./old/check generate "$PWD/fixture/interest.sqlite"
cp "$PWD/fixture/interest.sqlite" "$PWD/fixture/working.sqlite"
TZ=UTC ./new/check rewrite "$PWD/fixture/working.sqlite"
TZ=UTC ./old/check read "$PWD/fixture/working.sqlite"
```

The included XCTest copies the fixture before opening it so CI never modifies
the tracked input. It covers ordinary candidate loader and save/reopen and
does not depend on timezone-specific daily-profile bucket recomputation.
A full macOS CI run remains required before merging the architectural change.
