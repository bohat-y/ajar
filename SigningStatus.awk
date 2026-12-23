# Parse "security find-identity -p codesigning" (both sections, TN3161).
# Never echo a raw record. Names and certificate hashes stay out of logs.
/^[[:space:]]*Matching identities/ { section = 1; next }
/^[[:space:]]*Valid identities only/ { section = 2; next }
/^[[:space:]]*[0-9]+\) [[:xdigit:]]+ "Apple Development:/ {
    if (section == 1) {
        pairs++
        if (match($0, /CSSMERR_[A-Z0-9_]+/)) {
            reason = substr($0, RSTART, RLENGTH)
            errors[reason]++
        }
    } else if (section == 2) {
        valid++
    }
}
END {
    if (section != 2 || valid+0 > pairs+0) {
        print "UNKNOWN  Could not read the file-keychain identity list."
        exit
    }
    printf "Apple Development in file keychains  Certificates %s  Key pairs %d  Valid %d\n", certs, pairs, valid
    for (reason in errors) print "Validation result  " reason
    if (valid > 1)
        print "MULTIPLE  Choose the intended Apple Development identity locally with SIGN_IDENTITY."
    else if (valid == 1)
        print "VALID  One matching identity passed validation. Test it with make source-signing-check."
    else if (pairs > 0)
        print "INVALID  A key pair exists. Check certificate dates and the trust chain in Keychain Access."
    else if (certs == "unknown")
        print "UNKNOWN  Certificate lookup failed. Run the check in your signed-in Mac Terminal."
    else if (certs+0 > 0)
        print "NO PAIR  Certificate visible without a matching accessible signing key. Check Xcode for Missing Private Key."
    else
        print "NONE  No matching certificate in the searched files. Check the selected team and certificate status in Xcode."
}
