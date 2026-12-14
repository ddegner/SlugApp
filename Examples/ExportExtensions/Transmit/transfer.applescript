use framework "Foundation"
use framework "AppKit"
use scripting additions

-- Wait for a cold launch to finish before asking for the favorite. A launch
-- event carrying the first lookup can leave that lookup without a reply.
on readyForLookup(stopPath)
    set fm to current application's NSFileManager's defaultManager()
    set apps to current application's NSRunningApplication
    set activeCopies to apps's runningApplicationsWithBundleIdentifier:"com.panic.Transmit"
    if (activeCopies's |count|()) is 0 then
        set appURL to current application's NSURL's fileURLWithPath:"/Applications/Transmit.app"
        set workspace to current application's NSWorkspace's sharedWorkspace()
        set targetApp to workspace's launchApplicationAtURL:appURL options:0 configuration:(current application's NSDictionary's dictionary()) |error|:(missing value)
        if targetApp is missing value then return "launch"
    else
        if (activeCopies's |count|()) is not 1 then return "launch"
        set targetApp to activeCopies's firstObject()
    end if
    if (targetApp's bundleURL()'s |path|() as text) is not "/Applications/Transmit.app" then return "launch"
    set deadline to current application's NSDate's dateWithTimeIntervalSinceNow:45
    repeat until (targetApp's isFinishedLaunching()) as boolean
        if (fm's fileExistsAtPath:stopPath) as boolean then return "stopped"
        if (targetApp's isTerminated()) as boolean or (deadline's timeIntervalSinceNow()) < 0 then return "launch"
        current application's NSRunLoop's mainRunLoop()'s runUntilDate:(current application's NSDate's dateWithTimeIntervalSinceNow:0.1)
    end repeat
    return (targetApp's processIdentifier()) as text
end readyForLookup

-- Transmit supplies the connection, credentials and initial directory.
-- Retain the specific browser returned on connect even if the user switches tabs.
on openTarget(favName, pinnedID, leafNames, childName)
    tell application "/Applications/Transmit.app"
        with timeout of 60 seconds
            set candidates to get (every favorite whose name is favName)
        end timeout
        if (count candidates) is not 1 then return "favorite"
        set account to item 1 of candidates
        considering case
            if (name of account as text) is not favName then return "favorite"
        end considering
        if pinnedID is not "" and (identifier of account as text) is not pinnedID then return "favorite"
        if (protocol of account) is not SFTP then return "favorite"
        set serverName to address of account
        set accountName to user name of account
        set requestedFolder to get remote path of account
        activate
        if (count documents) is 0 then
            set newWindow to make new document
        else
            set newWindow to make new document at before front document
        end if
        set transferTab to get current tab of newWindow
        tell transferTab
            if (connect to account) is not true then return "connection"
            set targetBrowser to get remote browser
        end tell
        tell targetBrowser
            if not remote then return "connection"
            if (address is not serverName) then return "connection"
            if accountName is not missing value and accountName is not "" and username is not accountName then return "connection"
            set targetFolder to root path
            if targetFolder is missing value or targetFolder is "" then return "connection"
            if requestedFolder is not missing value and requestedFolder is not "" then
                considering case
                    if requestedFolder starts with "/" and requestedFolder is not targetFolder and requestedFolder is not (targetFolder & "/") and (requestedFolder & "/") is not targetFolder then return "connection"
                end considering
            end if
            set browserID to identifier
            if childName is not "" then
                set childPath to targetFolder
                if childPath does not end with "/" then set childPath to childPath & "/"
                set childPath to childPath & childName
                set originalNames to get name of every browser item
                if originalNames contains childName then
                    set matches to get (every browser item whose name is childName)
                    if (count matches) is not 1 then return "collision"
                    set existingChild to item 1 of matches
                    if (item type of existingChild) is not folder item then return "collision"
                    considering case
                        if (name of existingChild) is not childName then return "collision"
                    end considering
                else
                    if not remote or identifier is not browserID or address is not serverName then return "changed"
                    considering case
                        if root path is not targetFolder then return "changed"
                    end considering
                    if (create folder named childName) is not true then return "connection"
                end if
                if (change location to path childPath) is not true then return "connection"
                if not remote or identifier is not browserID or address is not serverName then return "changed"
                considering case
                    set targetFolder to root path
                    if targetFolder is not childPath and targetFolder is not (childPath & "/") then return "changed"
                end considering
            end if
            set existingNames to get name of every browser item
        end tell
        repeat with leaf in leafNames
            if existingNames contains (contents of leaf) then return "collision"
        end repeat
        return {targetBrowser, browserID, targetFolder, serverName}
    end tell
end openTarget

on sendImage(sessionInfo, filePath)
    set {targetBrowser, browserID, targetFolder, serverName} to sessionInfo
    tell application "/Applications/Transmit.app"
        tell targetBrowser
            if not remote or identifier is not browserID or address is not serverName then return "changed"
            considering case
                if root path is not targetFolder then return "changed"
            end considering
            my signalProgress("sending")
            -- Bare "ask" compiles as Cocoa's save option (savo/ask ), which Transmit rejects with -1700.
            -- Use the ask-on-duplicate enumerator from Transmit.sdef (resu/aTRN).
            set didUpload to upload item at path filePath to targetFolder with resume mode «constant resuaTRN» without continue after error
            if didUpload is true then return "accepted"
            return "uncertain"
        end tell
    end tell
end sendImage

on signalProgress(stateText)
    set lineText to current application's NSString's stringWithString:(stateText & linefeed)
    set payload to lineText's dataUsingEncoding:(current application's NSUTF8StringEncoding)
    current application's NSFileHandle's fileHandleWithStandardOutput()'s writeData:payload
end signalProgress

on run argv
    if (item 1 of argv) is "prepare" then return my readyForLookup(item 2 of argv)
    set {commandName, targetPID, favName, pinnedID, stopPath, childName} to argv
    if commandName is not "deliver" then return "invalid"
    set fm to current application's NSFileManager's defaultManager()
    set inputData to current application's NSFileHandle's fileHandleWithStandardInput()'s readDataToEndOfFile()
    set paths to current application's NSJSONSerialization's JSONObjectWithData:inputData options:0 |error|:(missing value)
    if paths is missing value or (paths's |count|() as integer) is 0 then return "invalid"
    set leafNames to (paths's valueForKey:"lastPathComponent") as list
    if (fm's fileExistsAtPath:stopPath) as boolean then return "stopped"
    try
        set stateText to my readyForLookup(stopPath)
        if stateText is not targetPID then return "launch"
        with timeout of 120 seconds
            set sessionInfo to my openTarget(favName, pinnedID, leafNames, childName)
        end timeout
        if class of sessionInfo is text then return sessionInfo
        with timeout of 7200 seconds
            repeat with onePath in (paths as list)
                if (fm's fileExistsAtPath:stopPath) as boolean then return "stopped"
                set outcome to my sendImage(sessionInfo, contents of onePath)
                if outcome is not "accepted" then return outcome
                my signalProgress(outcome)
            end repeat
        end timeout
    on error number codeNumber
        if codeNumber is -1743 then return "permission"
        if codeNumber is -1712 then return "timeout"
        return "error " & codeNumber
    end try
    return "done"
end run
