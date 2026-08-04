sudo bash <<'EOF'
#!/usr/bin/env bash
set -o noclobber
set -o nounset
set -o pipefail


clear || true

stringNotContain() { case $2 in *$1* ) return 1 ;; *) return ;; esac ;}

# Function to revert CA file changes
revert_ca_changes() {
    if [[ "$ca_file_created" == "true" ]]; then
        echo "Removing newly created CA file: $target_ca_filename"
        rm -f "$target_ca_filename"
        echo "CA file removed."
    elif [[ -n "$ca_file_backup" && -f "$ca_file_backup" ]]; then
        echo "Restoring CA file from backup: $ca_file_backup"
        mv "$ca_file_backup" "$target_ca_filename"
        echo "CA file restored."
    fi
}

# Check if script is running as sudo
if [ "$EUID" -ne 0 ]; then
    echo "Error: This script must be run as root."
    exit 1
fi

# check if sshd config file exists
sshd_config_filename='/etc/ssh/sshd_config'
if [[ ! -f "$sshd_config_filename" ]]; then
    echo "Error: SSH configuration file not found at $sshd_config_filename. Exiting."
    exit 1
fi

# Find sshd binary (location varies by OS)
if command -v sshd >/dev/null 2>&1; then
    sshd_path=$(command -v sshd)
elif [ -f /usr/sbin/sshd ]; then
    sshd_path=/usr/sbin/sshd
elif [ -f /usr/lib/ssh/sshd ]; then
    sshd_path=/usr/lib/ssh/sshd  # Solaris
elif [ -f /opt/openssh/sbin/sshd ]; then
    sshd_path=/opt/openssh/sbin/sshd  # AIX with custom OpenSSH
else
    echo "Error: Could not find sshd binary"
    exit 1
fi
ca='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCplCh+zBV0Sh94Er7aGI8uKuRxd22DJNDcLfKef5De+vK2yOPRvJmpF83m1fPGJnXR1fpBhYF/wIbK4pVYIC5PWydmqDhtPMEzcyRnatQzm08opcr3cikPsmRZ2jDR/wciQ40kbD2bp/ZJjMDAiYA6x3NFBg72tIa1UovrE44mIn70bzdkO/JwVd3xqIrkMB5FUNdgMLJfAsoTjUR8Eaw3XITcqLPzdmen6vinBszI9iKGkLRa48Y2dhxGE1kuyDGAMyPs/wjPww3xqrg2OrTOg2OzU9d56Br6HvRdDvVxfs8I1gvdFhEspYFryotLMlKXUsoULZXZ28lkYdJ58rrx31IpgtOKqQOADUkg1jpvUosg7HwYZT2DduXBzaJeu3uwsk3x2hGNHyGWY2jVRDhuFXAEAwiLKFEtK4Vw2yQWHBZhS9Cc4Afc0mF1/ZLKKgnjEi3GE3XXKtVPHTAqz0pB/9WX3ABaiZZ//OrsiI8x2BPb+/0us5ejfW9V65aSGbJBrBw7qtxQJqZpomdeHSWPEQbTQM8umZ9NRQXCLoT973dTlh0o8p5qNTDRSbZcC+EHWtwPO+HPdhLm8YQzh76fGa+XLs7ZL71x35wvzw3+QRz9IL8v387e44JOGpayfpzbhlr0Y8TnfuyVmOt7GZFDSUf9A5nZBT1ucK/+VBVFOw=='
previous_ca_key=''
ca_filename='SIA_ssh_public_CA.pub'

# Extract just the key part (without comment) for matching
# SSH public key format: <type> <key-data> [comment]
# We want to match on the first two fields only
ca_key_only=$(echo "$ca" | awk '{print $1 " " $2}')
previous_ca_key_only=$(echo "$previous_ca_key" | awk '{print $1 " " $2}')


# Check if sshd supports -T flag (available in OpenSSH 5.2+)
echo "Checking effective SSH configuration..."
sshd_supports_T=true

# Test if sshd -T is supported
sshd_test_output=$($sshd_path -T 2>&1)
sshd_test_exit=$?

# Check for various error patterns indicating -T is not supported
if [ $sshd_test_exit -ne 0 ]; then
    if echo "$sshd_test_output" | grep -qE "(illegal option|invalid option|unknown option|command not found)"; then
        sshd_supports_T=false
    fi
fi

if [ "$sshd_supports_T" = true ]; then
    # Use sshd -T to get the EFFECTIVE configuration (preferred method)
    effective_sshd_config=$($sshd_path -T 2>&1)
    sshd_exit_code=$?

    if [ $sshd_exit_code -ne 0 ]; then
        echo "Error: Failed to retrieve SSH configuration using 'sshd -T'."
        echo "This indicates a problem with the SSH configuration."
        echo "Error details:"
        echo "$effective_sshd_config"
        echo "Please fix the SSH configuration errors and re-run this script."
        exit 1
    fi
fi

trusted_ca_target=""
using_existing_config=false

# Extract TrustedUserCAKeys from configuration
if [ "$sshd_supports_T" = true ]; then
    trusted_ca_target=$(echo "$effective_sshd_config" | grep -i "^trustedusercakeys" | awk '{print $2}' || true)

    # Handle the case where sshd -T returns "none" (meaning not configured)
    if [[ "$trusted_ca_target" == "none" ]]; then
        trusted_ca_target=""
    fi
else
    # Fallback: Parse main sshd_config directly (for older SSH versions)
    # Note: This won't detect settings in Include files
    echo "Warning: Using fallback method. Include directives will not be processed."
    trusted_ca_target=$(grep -E '^\s*TrustedUserCAKeys\s+' "$sshd_config_filename" 2>/dev/null | grep -v '^\s*#' | awk '{print $2}' | head -1 || true)
fi

if [[ -n "$trusted_ca_target" ]]; then
    echo "Detected existing TrustedUserCAKeys configuration: $trusted_ca_target"

    if [[ -f "$trusted_ca_target" ]]; then
        echo "Using existing CA file: $trusted_ca_target"
        target_ca_filename="$trusted_ca_target"
        using_existing_config=true
    else
        echo "Error: TrustedUserCAKeys file '$trusted_ca_target' not found."
        echo "The effective SSH configuration references a non-existent file."
        echo "Please fix the SSH configuration and re-run the script."
        exit 1
    fi
fi

# If not configured, use default naming convention
if [[ -z "${target_ca_filename:-}" ]]; then
    target_ca_filename="/etc/ssh/${ca_filename}"
    echo "TrustedUserCAKeys not configured."
fi

# Create the CA file if it doesn't exist
ca_file_backed_up=false
ca_file_created=false
ca_file_backup=""

if [[ ! -f "$target_ca_filename" ]]; then
    echo "CA file not found. Creating new file: $target_ca_filename"
    if ! echo "$ca" > "$target_ca_filename" 2>/dev/null; then
        echo "Error: Failed to create CA file. The directory may be immutable or permissions are insufficient."
        echo "To check for a Solaris immutable/quarantine attribute, run: ls -v/@ /etc/ssh"
        echo "To remove an immutable attribute (if set), run: chmod S-ci /etc/ssh"
        exit 1
    fi
    echo "New CA key added to file: $target_ca_filename"
    ca_file_created=true

else
    # Check if the current CA key already exists in the file (active or commented)
    ca_key_data=$(echo "$ca" | awk '{print $2}')

    if grep -q "$ca_key_data" "$target_ca_filename" 2>/dev/null; then
        # Check if there's at least one active (non-commented) instance
        # Count non-commented lines (Solaris-compatible)
        active_ca_count=$(grep "$ca_key_data" "$target_ca_filename" 2>/dev/null | grep -v "^[ 	]*#" | wc -l | tr -d ' \t\n\r')

        # Ensure we have a numeric value
        if [ -z "$active_ca_count" ]; then
            active_ca_count=0
        fi

        if [ "$active_ca_count" -gt 0 ] 2>/dev/null; then
            echo "CA key already exists and is active in $target_ca_filename"
        else
            # All instances are commented out
            echo "Warning: The CA key exists but is currently commented out in $target_ca_filename."
            echo ""
            echo "To reactivate this key, perform the following steps manually:"
            echo "1. Edit the file: sudo vi $target_ca_filename"
            echo "2. Locate the commented CA key line"
            echo "3. Remove the comment prefix '#' to enable the key"
            echo "4. Save and exit the editor"
            exit 1
        fi
    else
        # CA key doesn't exist, add it - backup before making changes
        timestamp=$(date +"%Y%m%d-%H%M%S")
        ca_file_basename=$(basename "$target_ca_filename")
        ca_file_backup="/etc/ssh/${ca_file_basename%.pub}_${timestamp}.bak.pub"
        cp "$target_ca_filename" "$ca_file_backup"
        echo "Backup created: $ca_file_backup"
        ca_file_backed_up=true

        if ! echo "$ca" >> "$target_ca_filename" 2>/dev/null; then
            echo "Error: Failed to modify CA file. The file may be immutable or permissions are insufficient."
            echo "To check for a Solaris immutable attribute, run: ls -v/@ $target_ca_filename"
            echo "To remove an immutable attribute (if set), run: chmod S-ci $target_ca_filename"
            rm -f "$ca_file_backup"
            exit 1
        fi
        echo "New CA key added to file: $target_ca_filename"
    fi

    # Always check if old known key exists and needs to be commented (runs regardless of new key status)
    if [[ -n "$previous_ca_key" ]]; then
        # Check if there are any active (non-commented) instances of the old key
        active_old_keys_count=0
        previous_key_data=$(echo "$previous_ca_key" | awk '{print $2}')
        if grep -q "$previous_key_data" "$target_ca_filename" 2>/dev/null; then
            # Count non-commented lines (Solaris-compatible)
            active_old_keys_count=$(grep "$previous_key_data" "$target_ca_filename" 2>/dev/null | grep -v "^[ 	]*#" | wc -l | tr -d ' \t\n\r')
            # Ensure we have a numeric value
            if [ -z "$active_old_keys_count" ]; then
                active_old_keys_count=0
            fi
        fi

        if [ "$active_old_keys_count" -gt 0 ] 2>/dev/null; then
            echo "Detected $active_old_keys_count active instance(s) of previous CA key that need to be commented out."

            # Only backup if we haven't already backed up during CA key addition
            if [[ "$ca_file_backed_up" == "false" ]]; then
                timestamp=$(date +"%Y%m%d-%H%M%S")
                ca_file_basename=$(basename "$target_ca_filename")
                ca_file_backup="/etc/ssh/${ca_file_basename%.pub}_${timestamp}.bak.pub"
                cp "$target_ca_filename" "$ca_file_backup"
                echo "Backup created: $ca_file_backup"
            fi

            tmpfile=$(mktemp)

            # Extract the key data once before the loop (first 50 chars for comparison)
            previous_key_only_data=$(echo "$previous_ca_key" | awk '{print $2}' | cut -c1-50)

            # Process file line by line
            commented_count=0
            while IFS= read -r line || [ -n "$line" ]; do
                # Skip empty lines - preserve them
                if [ -z "$line" ]; then
                    echo "" >> "$tmpfile"
                    continue
                fi

                # Check if line starts with # (is already commented)
                first_char=$(echo "$line" | cut -c1)
                if [ "$first_char" = "#" ]; then
                    echo "$line" >> "$tmpfile"
                    continue
                fi

                # Check if line starts with whitespace then #
                if echo "$line" | grep -q "^[ 	]*#"; then
                    echo "$line" >> "$tmpfile"
                    continue
                fi

                # Extract first 50 chars of key data from this line for comparison
                # Handle both formats: "ssh-rsa KEY comment" and "KEY comment"
                line_key_prefix=$(echo "$line" | awk '{print $2}' | cut -c1-50 2>/dev/null)
                if [ -z "$line_key_prefix" ]; then
                    # Try $1 if $2 is empty (in case format is just "KEY comment")
                    line_key_prefix=$(echo "$line" | awk '{print $1}' | cut -c1-50 2>/dev/null)
                fi

                # Compare key prefixes
                if [ "$line_key_prefix" = "$previous_key_only_data" ] && [ -n "$line_key_prefix" ]; then
                    # This is the old key, comment it out
                    echo "# OLD KEY - $(date): $line" >> "$tmpfile"
                    commented_count=$((commented_count + 1))
                else
                    # Different key, keep as-is
                    echo "$line" >> "$tmpfile"
                fi
            done < "$target_ca_filename"

            if ! mv "$tmpfile" "$target_ca_filename" 2>/dev/null; then
                echo "Error: Failed to modify CA file. The file may be immutable or permissions are insufficient."
                echo "To check for a Solaris immutable attribute, run: ls -v/@ $target_ca_filename"
                echo "To remove an immutable attribute (if set), run: chmod S-ci $target_ca_filename"
                rm -f "$tmpfile"
                rm -f "$ca_file_backup"
                exit 1
            fi
            echo "Successfully commented out $commented_count instance(s) of previous CA key."
        fi
    fi
fi


# Check if SSH configuration needs to be updated
if [[ "$using_existing_config" == "true" ]]; then
    echo "Configuration is up to date. Deployment completed successfully."
else
    # Need to configure SSH - no TrustedUserCAKeys exists
    echo "Try to add TrustedUserCAKeys entry to sshd_config:"


    # Backing up the config file before
    timestamp=$(date +"%Y%m%d-%H%M%S")
    sshd_config_backup="/etc/ssh/sshd_config.${timestamp}.bak"

    if ! cp /etc/ssh/sshd_config "$sshd_config_backup"; then
        echo "Error: Failed to create backup of sshd_config file."
        echo "Backup destination: $sshd_config_backup"
        echo "Please check the sshd_config file manually and verify system permissions."
        echo "Deployment process terminated."
        exit 1
    fi
    echo "sshd_config backup created: $sshd_config_backup"

    # Find the best position to insert TrustedUserCAKeys
    # Check if there are any Match blocks in the config
    match_line_num=$(grep -ni "^[[:space:]]*match[[:space:]]" "$sshd_config_filename" | head -1 | cut -d: -f1 || true)

    # NOTE: the original script used `sed -i` here. Solaris 11.4's stock
    # /usr/bin/sed does not support the GNU `-i` in-place edit flag, so that
    # call fails on Solaris. We instead build the new file with awk and mv
    # it into place, matching the temp-file-then-mv pattern already used
    # elsewhere in this script (both awk and mv are portable across
    # Linux/Solaris/AIX).
    if [[ -n "$match_line_num" ]]; then
        # Insert before the first Match block to ensure global scope
        echo "Detected Match block at line $match_line_num. Inserting TrustedUserCAKeys directive above it."
        echo "Adding TrustedUserCAKeys entry to sshd_config with value: $target_ca_filename"

        tmp_sshd_config=$(mktemp)
        if ! awk -v n="$match_line_num" -v line="TrustedUserCAKeys $target_ca_filename" \
            'NR==n {print line} {print}' "$sshd_config_filename" > "$tmp_sshd_config" \
            || ! mv "$tmp_sshd_config" "$sshd_config_filename" 2>/dev/null; then
            echo "Error: Failed to modify sshd_config. The file may be immutable or permissions are insufficient."
            echo "To check for a Solaris immutable attribute, run: ls -v/@ /etc/ssh/sshd_config"
            echo "To remove an immutable attribute (if set), run: chmod S-ci /etc/ssh/sshd_config"
            rm -f "$tmp_sshd_config"
            rm -f "$sshd_config_backup"
            revert_ca_changes
            echo "All changes have been reverted."
            exit 1
        fi
    else
        # No Match blocks, safe to append at the end
        echo "No Match block detected. Appending TrustedUserCAKeys directive at the end of the file."
        echo "Adding TrustedUserCAKeys entry to sshd_config with value: $target_ca_filename"
        # Ensure file ends with newline so TrustedUserCAKeys is on its own line (avoids "Bad SSH2 mac spec" when last line has no trailing newline)
        if [ -s "$sshd_config_filename" ] && [ "$(tail -c 1 "$sshd_config_filename" | wc -l)" -eq 0 ]; then
            echo "" >> "$sshd_config_filename"
        fi
        if ! echo "TrustedUserCAKeys $target_ca_filename" >> "$sshd_config_filename" 2>/dev/null; then
            echo "Error: Failed to modify sshd_config. The file may be immutable or permissions are insufficient."
            echo "To check for a Solaris immutable attribute, run: ls -v/@ /etc/ssh/sshd_config"
            echo "To remove an immutable attribute (if set), run: chmod S-ci /etc/ssh/sshd_config"
            rm -f "$sshd_config_backup"
            revert_ca_changes
            echo "All changes have been reverted."
            exit 1
        fi
    fi

    # Check new configuration and revert if with errors
    set +e  # Temporarily disable exit on error
    $sshd_path -t
    config_ok=$?
    set -e  # Re-enable exit on error
    with_errors=true
    if [ $config_ok -eq 0 ]; then
        echo "Trusted CA configuration applied successfully to: $target_ca_filename"
        with_errors=false
    else
        echo ""
        echo "Error: SSH configuration validation failed. Reverting to previous configuration. Error code: $config_ok"
        mv "$sshd_config_backup" /etc/ssh/sshd_config
        echo "sshd_config restored from backup."
        revert_ca_changes
        echo "All changes have been reverted."
        exit 1
    fi

    # Restart the sshd server
    os_name=$(uname -s)
    exit_code=0

    if [[ $os_name == "SunOS" ]]; then
        if svcs network/ssh >/dev/null 2>&1; then
            svcadm restart network/ssh
            exit_code=$?
        elif svcs ssh >/dev/null 2>&1; then
            svcadm restart ssh
            exit_code=$?
        else
            echo "Error: Could not find SSH service in SMF"
            exit_code=1
        fi
    elif [[ $os_name == "AIX" ]]; then
        stopsrc -s sshd > /dev/null 2>&1
        sleep 2
        startsrc -s sshd > /dev/null 2>&1
        exit_code=$?
    else
        # Linux - check the sshd service name
        services_output=$(systemctl list-units --type=service --all)
        if echo "$services_output" | grep -q "ssh.service"; then
           ssh_service="ssh.service"
        else
           ssh_service="sshd.service"
        fi
        systemctl restart $ssh_service
        exit_code=$?
    fi
    if [ $exit_code -eq 0 ]; then
        echo "sshd service restarted successfully"
        if [ -z $with_errors ]; then
            echo "Deployment completed with errors"
        else
            sshd_conf=$($sshd_path -T 2>&1)
            if stringNotContain "ssh-ed25519-cert-v01@openssh.com" "$sshd_conf"; then
              echo "Deployment failed. Verify that the target host meets all system requirements."
              echo "Refer to CyberArk documentation for supported platforms:"
              echo "https://docs.cyberark.com/ispss-access/latest/en/content/setup/add-manage-platforms.htm#:~:text=Currently%20supported%20operating%20systems%20and%20platforms"
              exit 1
            fi

            # Validate TrustedUserCAKeys is correctly applied
            effective_ca_keys=$(echo "$sshd_conf" | grep -i "trustedusercakeys" | awk '{print $2}' || true)
            if [[ "$effective_ca_keys" != "$target_ca_filename" ]]; then
                echo "Warning: TrustedUserCAKeys validation failed."
                echo "Expected: $target_ca_filename"
                echo "Detected: $effective_ca_keys"
                echo "This may be caused by Match block or other configuration conflicts"
                echo "Please review the SSH configuration manually."
                exit 1
            fi

            if stringNotContain "$ca_filename" "$sshd_conf"; then
               echo "Warning: $ca_filename not found in the effective TrustedUserCAKeys configuration."
            fi
            echo "TrustedUserCAKeys validation successful: $effective_ca_keys"
            echo "Deployment completed successfully."
        fi
    else
        echo "Fatal error: sshd service failed to restart."
        echo "Reverting sshd_config to previous version..."
        mv "$sshd_config_backup" /etc/ssh/sshd_config
        echo "sshd_config restored from backup."
        revert_ca_changes
        echo "All changes have been reverted."
        echo "Please restart sshd manually and check system logs for errors."
        echo "Deployment failed."
        exit 1
    fi
fi
EOF