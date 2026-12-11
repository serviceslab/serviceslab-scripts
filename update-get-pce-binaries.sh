#!/bin/bash
# update-get-pce-binaries.sh
#
# Generates get-pce-binaries.sh -- a script with an if/elif chain keyed on
# $pce_version that downloads the matching PCE rpm, UI rpm, compatibility matrix,
# and VEN bundles for the chosen version.
#
# Caller contract (exported by the Jenkins job -- unchanged):
#   repo                 Artifactory host/path listing PCE major.minor dirs
#   repo_compatibility   Artifactory host/path listing compatibility-matrix builds
#   target_script        output path for the generated get-pce-binaries.sh
#
# VEN selection rule: for each PCE patch, emit one bundle per release line from
# the PCE's own major down to VEN_MAJORS_BACK majors behind, choosing the newest
# bundle whose version is <= the PCE patch. BOTH bounds are checked against the
# bundle's ACTUAL version (not the directory it sits in) -- an older bundle can
# live inside a newer GA dir, so bounding on the directory alone used to let
# bundles more than VEN_MAJORS_BACK majors behind slip through.

VEN_MAJORS_BACK=3

# Fetch a directory listing and emit regex matches, one per line.
scrape() { curl -s "$1" | grep -oP "$2"; }

# major portion of a dotted version ("26.2" -> 26, "23.2.10" -> 23), base-10.
major_of() { echo "$((10#${1%%.*}))"; }

# True when version $1 <= version $2 (version-sorted).
version_le() { [[ "$(printf '%s\n%s' "$1" "$2" | sort -V | head -n1)" == "$1" ]]; }

# ---------------------------------------------------------------------------
# Start the generated script (shebang + working dir) in a temp file.
# ---------------------------------------------------------------------------
temp_target_script=${target_script/.sh/.tmp}
# Guard the rare case where target_script has no ".sh" (then the substitution is
# a no-op and temp would equal target); keep them distinct.
[[ "$temp_target_script" == "$target_script" ]] && temp_target_script="${target_script}.tmp"

cat <<EOF > "$temp_target_script"
#!/bin/bash
# get-pce-binaries.sh
cd /tmp
EOF

# ---------------------------------------------------------------------------
# Latest compatibility matrix (highest build dir -> newest matrix file).
# ---------------------------------------------------------------------------
latest_compat_build=$(scrape "https://$repo_compatibility/" 'href="\K[0-9]+(?=/")' | sort -nr | head -n1)
if [[ -n "$latest_compat_build" ]]; then
    compat_file=$(scrape "https://$repo_compatibility/$latest_compat_build/" \
        'illumio-release-compatibility-[0-9]+-[0-9]+\.tar\.bz2' | sort -V | tail -n1)
    if [[ -n "$compat_file" ]]; then
        compat_url="https://$repo_compatibility/$latest_compat_build/$compat_file"
        echo "Compatibility matrix: $compat_url" >&2
    fi
fi

# ---------------------------------------------------------------------------
# Walk every PCE major.minor -> patch and write a download block per patch.
# ---------------------------------------------------------------------------
major_minor_list=$(scrape "https://$repo/" 'href="\K[0-9]+\.[0-9]+(?=/")' | sort --version-sort --unique)

first_if_statement=true

for major_minor_version in $major_minor_list; do
    pce_major=$(major_of "$major_minor_version")
    minimum_ven_major=$((pce_major - VEN_MAJORS_BACK))

    ga_url="https://$repo/$major_minor_version/GA%20Releases/"
    patch_list=$(scrape "$ga_url" 'href="\K[0-9]+\.[0-9]+\.[0-9]+(?=/")' | sort --version-sort --unique)

    for patch in $patch_list; do
        echo "Processing version $patch..." >&2

        # Latest PCE + UI rpm for this patch.
        pkgs_url="https://$repo/$major_minor_version/GA%20Releases/$patch/pce/pkgs/"
        pce_pkg=$(scrape "$pkgs_url" 'illumio-pce-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.el9\.x86_64\.rpm' | sort --version-sort | tail -n1)
        ui_pkg=$(scrape "${pkgs_url}UI/" 'illumio-pce-ui-[0-9]+\.[0-9]+\.[0-9]+\.UI[0-9]-[0-9]+\.x86_64\.rpm' | sort --version-sort | tail -n1)

        if [[ -z "$pce_pkg" || -z "$ui_pkg" ]]; then
            echo "Skipping $patch - missing PCE or UI package" >&2
            continue
        fi

        # Collect one VEN bundle per release line from this PCE's major down to
        # VEN_MAJORS_BACK majors behind: newest bundle that is <= the PCE patch
        # and not more than VEN_MAJORS_BACK majors behind (checked on the bundle's
        # real version, so an old bundle in a newer dir is still rejected).
        ven_bundles=()
        for ven_line in $major_minor_list; do
            ven_line_major=$(major_of "$ven_line")
            # Original directory window (kept as a cheap pre-filter): the release
            # line must be within VEN_MAJORS_BACK majors AND <= this PCE's
            # major.minor. The real fix below is the bundle-version lower bound.
            (( ven_line_major >= minimum_ven_major )) || continue
            version_le "$ven_line" "$major_minor_version" || continue

            ven_line_url="$repo/$ven_line/GA%20Releases/"
            # Newest patch first so the first acceptable bundle we find is the newest.
            ven_patch_list=$(scrape "$ven_line_url" 'href="\K[0-9]+\.[0-9]+\.[0-9]+(?=/")' \
                | sort --version-sort --unique --reverse)

            for ven_patch_dir in $ven_patch_list; do
                ven_url="$ven_line_url$ven_patch_dir/ven/bundle/"
                file=$(scrape "https://$ven_url" 'illumio-ven-bundle-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.tar\.bz2' \
                    | sort -V | tail -n1)
                [[ -n "$file" ]] || continue

                ven_patch=$(echo "$file" | grep -oP '[0-9]+\.[0-9]+\.[0-9]+')
                ven_major=$(major_of "$ven_patch")

                # Too new (bundle > PCE patch): keep scanning older patch dirs.
                version_le "$ven_patch" "$patch" || continue
                # Within upper bound: accept only if also within VEN_MAJORS_BACK.
                # If it is too old, every older patch here is too old too -> stop.
                if (( ven_major >= minimum_ven_major )); then
                    ven_bundles+=("https://$ven_url$file")
                fi
                break
            done
        done

        # Report the selected bundles (progress only).
        printf '%s\n' "${ven_bundles[@]}" | sort --unique >&2

        # if/elif guard for this patch.
        if $first_if_statement; then
            echo "if [[ \$pce_version == \"$patch\" ]]; then" >> "$temp_target_script"
            first_if_statement=false
        else
            echo "elif [[ \$pce_version == \"$patch\" ]]; then" >> "$temp_target_script"
        fi

        # Download block: PCE rpm, UI rpm, compatibility matrix.
        cat <<EOF >> "$temp_target_script"
  [ -f $pce_pkg ] || curl --remote-name https://$repo/$major_minor_version/GA%20Releases/$patch/pce/pkgs/$pce_pkg
  [ -f $ui_pkg ] || curl --remote-name https://$repo/$major_minor_version/GA%20Releases/$patch/pce/pkgs/UI/$ui_pkg
  [ -f $compat_file ] || curl --silent --remote-name $compat_url &
EOF

        # ... then each VEN bundle (backgrounded).
        for bundle in "${ven_bundles[@]}"; do
            echo "  [ -f $(basename "$bundle") ] || curl --silent --remote-name ${bundle} &" >> "$temp_target_script"
        done
    done
done

# Close the final if-block and return home.
cat <<EOF >> "$temp_target_script"
fi
cd
EOF

# Publish the generated script.
cp "$temp_target_script" "$target_script"
chmod +x "$target_script"
echo "Done updating $target_script" >&2
