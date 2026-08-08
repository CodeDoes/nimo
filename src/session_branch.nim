## Session Branching for NIMO
## Implements RFC 1000: alternative conversation paths.

import std/[json, strutils, os, times, strformat, tables]
import ./session_manager, ./config

type
  Branch* = ref object
    id*: string
    parentId*: string
    timestamp*: string
    messages*: seq[Message]

  SessionBranch* = ref object
    sessions*: seq[string]      # session IDs
    branches*: seq[Branch]      # actual branch data
    activeBranch*: int

proc newSessionBranch*(): SessionBranch =
  ## Creates a new session branch manager.
  result = SessionBranch.new()
  result.activeBranch = 0

proc addBranch*(s: var SessionBranch, parentId: string): string =
  ## Creates a new branch from a parent message ID.
  let branchId = "branch_" & now().format("yyyyMMddHHmmss") & "_" & $s.branches.len
  s.branches.add(Branch(
    id: branchId,
    parentId: parentId,
    timestamp: nowStr(),
    messages: @[]
  ))
  return branchId

proc switchBranch*(s: var SessionBranch, branchId: string): bool =
  ## Switches to a branch by ID. Returns false if not found.
  for i in 0 ..< s.branches.len:
    if s.branches[i].id == branchId:
      s.activeBranch = i
      return true
  return false

proc getBranch*(s: SessionBranch, index: int): Branch =
  ## Gets a branch by index.
  if index < 0 or index >= s.branches.len:
    raise newException(IndexError, "Branch index out of range: " & $index)
  return s.branches[index]

proc getCurrentBranch*(s: SessionBranch): Branch =
  ## Gets the currently active branch.
  if s.branches.len == 0:
    raise newException(IndexError, "No branches exist")
  return s.branches[s.activeBranch]

proc listBranches*(s: SessionBranch): seq[string] =
  ## Lists all branch IDs with timestamps.
  result = @[]
  for b in s.branches:
    result.add(b.id & " (" & b.timestamp & ")")

proc addMessageToBranch*(s: var SessionBranch, msg: Message) =
  ## Adds a message to the current branch.
  if s.branches.len > 0:
    s.branches[s.activeBranch].messages.add(msg)

proc saveBranch*(s: SessionBranch, path: string) =
  ## Saves branch data to a JSON file.
  let dir = parentDir(path)
  if dir.len > 0 and dir != ".":
    createDir(dir)
  var j = newJObject()
  j["activeBranch"] = %s.activeBranch
  var branches = newJArray()
  for b in s.branches:
    var bj = newJObject()
    bj["id"] = %b.id
    bj["parentId"] = %b.parentId
    bj["timestamp"] = %b.timestamp
    var msgs = newJArray()
    for m in b.messages:
      var mj = newJObject()
      mj["id"] = %m.id
      mj["parentId"] = %m.parentId
      mj["timestamp"] = %m.timestamp
      mj["role"] = %roleToStr(m.role)
      mj["stopReason"] = %m.stopReason
      var content = newJArray()
      for part in m.content:
        var p = newJObject()
        p["type"] = %kindToStr(part.kind)
        if part.text.len > 0: p["text"] = %part.text
        if part.toolCallId.len > 0: p["toolCallId"] = %part.toolCallId
        if part.toolName.len > 0: p["toolName"] = %part.toolName
        if part.arguments.len > 0: p["arguments"] = %part.arguments
        if part.reportKind.len > 0: p["reportKind"] = %part.reportKind
        content.add(p)
      mj["content"] = content
      msgs.add(mj)
    bj["messages"] = msgs
    branches.add(bj)
  j["branches"] = branches
  writeFile(path, $j)

proc loadBranch*(s: var SessionBranch, path: string): bool =
  ## Loads branch data from a JSON file.
  if not fileExists(path):
    return false
  try:
    let j = parseJson(readFile(path))
    s.activeBranch = j["activeBranch"].getInt(0)
    s.branches = @[]
    for bj in j["branches"]:
      let b = Branch(
        id: bj["id"].str,
        parentId: bj["parentId"].str,
        timestamp: bj["timestamp"].str,
        messages: @[]
      )
      if bj.hasKey("messages"):
        for mj in bj["messages"]:
          var m = Message()
          m.id = mj["id"].str
          m.parentId = mj["parentId"].str
          m.timestamp = mj["timestamp"].str
          let roleStr = mj["role"].str
          m.role =
            case roleStr
            of "user": mrUser
            of "assistant": mrAssistant
            of "toolResult": mrToolResult
            else: mrAssistant
          m.stopReason = mj["stopReason"].str
          if mj.hasKey("content"):
            for c in mj["content"]:
              var part = ContentPart()
              let kindStr = c["type"].str
              case kindStr
              of "text": part.kind = ckText
              of "thinking": part.kind = ckThinking
              of "toolCall": part.kind = ckToolCall
              of "toolResult": part.kind = ckToolResult
              of "plan": part.kind = ckPlan
              of "report": part.kind = ckReport
              else: part.kind = ckText
              if c.hasKey("text"): part.text = c["text"].str
              if c.hasKey("toolCallId"): part.toolCallId = c["toolCallId"].str
              if c.hasKey("toolName"): part.toolName = c["toolName"].str
              if c.hasKey("arguments"): part.arguments = c["arguments"].str
              if c.hasKey("reportKind"): part.reportKind = c["reportKind"].str
              m.content.add(part)
          b.messages.add(m)
      s.branches.add(b)
    return true
  except:
    return false

proc mergeBranch*(s: var Session, sb: SessionBranch, branchId: string): string =
  ## Merges a branch back into the main session.
  ## Finds the branch by id in `sb`, validates that the branch parent message exists in `s`,
  ## and appends all the branch's messages to `s.messages` with updated unique IDs if needed
  ## to prevent ID collisions, keeping the parentId chain consistent.
  var targetBranch: Branch = nil
  for b in sb.branches:
    if b.id == branchId:
      targetBranch = b
      break
  if targetBranch == nil:
    return "Branch not found: " & branchId

  # Verify parentId exists in session messages
  var parentExists = false
  if targetBranch.parentId == "":
    parentExists = true # branch from start of session
  else:
    for m in s.messages:
      if m.id == targetBranch.parentId:
        parentExists = true
        break
  if not parentExists:
    return "Parent message " & targetBranch.parentId & " not found in session history."

  # Merge messages
  # To avoid ID collision with existing session messages, we can generate a new unique ID
  # for each merged message and map the parentId chain accordingly.
  var idMap = initTable[string, string]()
  idMap[targetBranch.parentId] = targetBranch.parentId

  var mergedCount = 0
  for m in targetBranch.messages:
    var newMsg = m
    let oldId = m.id
    let newId = "msg_" & $s.messages.len
    newMsg.id = newId
    idMap[oldId] = newId

    # Remap parentId
    if m.parentId.len > 0 and m.parentId in idMap:
      newMsg.parentId = idMap[m.parentId]

    s.messages.add(newMsg)
    inc mergedCount

  return &"Successfully merged {mergedCount} messages from branch {branchId}."

proc mergeBranch*(s: var Session, branchId: string): string =
  ## Merges a branch back into the main session.
  ## Look up branch files from the default active workspace directory.
  let branchFile = s.cwd / ".nimo" / "branches" / (branchId & ".json")
  if not fileExists(branchFile):
    return "Branch file not found: " & branchFile
  var sb = newSessionBranch()
  if not sb.loadBranch(branchFile):
    return "Failed to load branch data from: " & branchFile
  return s.mergeBranch(sb, branchId)

proc formatBranchList*(s: SessionBranch): string =
  ## Formats branch list for display.
  var result = "Branches:\n"
  if s.branches.len == 0:
    result.add("  (no branches)")
  else:
    for i in 0 ..< s.branches.len:
      let marker = if i == s.activeBranch: ">" else: " "
      result.add(&"  {marker} {s.branches[i].id}\n")
      result.add(&"     Parent: {s.branches[i].parentId}\n")
      result.add(&"     Time: {s.branches[i].timestamp}\n")
      result.add(&"     Messages: {s.branches[i].messages.len}\n")
  return result
