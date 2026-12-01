-- -----------------------------------------------------------------------
-- Downloading a pack and putting it in place
--
-- One part of the ITGMania Content Browser. The entry file beside this
-- folder lists every part in the order they load, and says what each is for.
-- -----------------------------------------------------------------------

local CB = ...

-- What this part uses from the parts before it. Everything named here was
-- set by a file that has already run; nothing here reaches forwards.
local BROWSER_DATA_DIR = CB.BROWSER_DATA_DIR
local DL               = CB.DL
local DlRequest        = CB.DlRequest
local InLibrary        = CB.InLibrary
local KeepNote         = CB.KeepNote
local LO               = CB.LO
local PlaySfx          = CB.PlaySfx
local Toast            = CB.Toast
local UrlEncode        = CB.UrlEncode
local WebBase          = CB.WebBase
local refs             = CB.refs
local NormalizeName    = CB.NormalizeName
local PATCH            = CB.PATCH
local Refresh          = CB.Refresh
local RAGEFILE_READ    = CB.RAGEFILE_READ
local RAGEFILE_WRITE   = CB.RAGEFILE_WRITE
local RELAY_OUT_WHY    = CB.RELAY_OUT_WHY
local RelayOut         = CB.RelayOut
local SMO_BASE         = CB.SMO_BASE
local ScanInstalled    = CB.ScanInstalled
local Sync             = CB.Sync
local Trim             = CB.Trim
local Trouble          = CB.Trouble
local state            = CB.state

-- ------------------------------------------------- where a download lands
--
-- A pack is unpacked through the engine into /Songs, and /Songs is every song
-- folder the game has at once: its own, plus any listed in Preferences.ini.
-- For a pack folder that does not exist yet, the engine tries the newest mount
-- first, and it mounts whole trees (AdditionalFolders*) before song folders
-- (AdditionalSongFolders*), each list in the order written. So a writable song
-- folder the player listed is where a download goes, ahead of any tree and of
-- the game's own Songs folder. (A note here once said a download always went
-- to the game's own folder. The engine was run to check; it does not.)
--
-- What the engine will not do is write into a folder listed ...ReadOnly -- or
-- say so. It carries on to the next folder that takes writes, and Unzip reports
-- success. That is the ITG System Image as shipped: its start script lists the
-- songs drive under AdditionalSongFoldersReadOnly (and mounts it read-only) on
-- every start, with /mnt/stepmania as the one writable tree, so every download
-- lands in /mnt/stepmania/Songs while the drive meant for songs sits untouched.
-- The installer can change that on the image. Where it has not, this asks
-- before a download goes somewhere the player did not mean it to.

-- The folders one preference lists, in the order the engine mounts them.
local function PrefDirs(name)
	local dirs = {}
	local ok, value = pcall(PREFSMAN.GetPreference, PREFSMAN, name)
	if not (ok and type(value) == "string") then return dirs end
	for dir in value:gmatch("[^,]+") do
		dir = Trim(dir)
		if dir ~= "" then dirs[#dirs+1] = dir end
	end
	return dirs
end

-- The player's song library, when a download cannot go into it: their song
-- folder is listed read-only and no writable one is. Returns nil otherwise.
-- instead is the Songs/ of the writable tree that gets the pack, or nil for
-- the game's own Songs folder.
--
-- Read-only whole trees are not counted. Those often carry themes or
-- noteskins rather than songs, and a question about a library the player does
-- not have would be worse than none.
function DL.ReadOnlyLibrary()
	if #PrefDirs("AdditionalSongFoldersWritable") > 0 then return nil end
	local ro = PrefDirs("AdditionalSongFoldersReadOnly")
	if #ro == 0 then return nil end
	local trees = PrefDirs("AdditionalFoldersWritable")
	return { dir = ro[#ro], instead = trees[#trees] and (trees[#trees] .. "/Songs") or nil }
end

-- Where a pack goes when the library will not take it, in words for a toast.
function DL.InsteadWords(lib)
	return (lib and lib.instead) or "the game's own Songs folder"
end

-- What the installer last noted about this machine, in installer.txt beside
-- the browser's saved state: { version = "0.9", ["songs-drive"] = "writable"
-- or "read-only" }. Empty when it never ran, or ran before it kept a note --
-- 0.8 and older -- which is how a machine that needs the installer run again
-- is told apart from one that has had it.
function DL.InstallerRecord()
	local rec = {}
	local f = RageFileUtil:CreateRageFile()
	if f:Open(BROWSER_DATA_DIR .. "installer.txt", RAGEFILE_READ) then
		local body = f:Read() or ""
		f:Close()
		for line in body:gmatch("[^\r\n]+") do
			local key, value = line:match("^%s*(%S+)%s+(.-)%s*$")
			if key then rec[key] = value end
		end
	end
	f:destroy()
	return rec
end

-- Before a download goes somewhere the player did not choose, ask. Once a
-- session: the answer stands for the downloads after it, and each of those
-- still says where it is going. Not at all when the player chose the
-- read-only drive when the installer offered to change it -- they know.
-- Returns whether to go ahead, and the library when it is one that will not
-- take the pack.
function DL.Gate(pack, song)
	local lib = DL.ReadOnlyLibrary()
	if not lib then return true, nil end
	if state.libraryOk then return true, lib end
	if DL.InstallerRecord()["songs-drive"] == "read-only" then return true, lib end
	state.libraryAsk = { pack = pack, song = song, dir = lib.dir, instead = lib.instead }
	return false, lib
end

-- ------------------------------------------------- a pack that partly unpacked
--
-- The engine's Unzip writes a pack's files in the order the zip stores them,
-- stops at the first one it cannot write, and calls the whole pack a failure,
-- though everything stored before that file is on disk by then and stays
-- there. Some pack zips were made with file names in an old DOS text encoding,
-- which the engine reads as UTF-8, and Windows will not make a folder with
-- such a name. In The Groove Redux 2 stopped that way on a superscript 2 in
-- the name of one of its bonus chart folders, 80 entries from the end, with
-- all 134 songs already in; and the browser said it couldn't be installed.
--
-- So when Unzip says no, this finds out what landed. A folder listing cannot
-- say: the game keeps each listing for thirty seconds without adding the
-- folders an unzip makes, and the unzip itself has the pack folder listed
-- before its first song folder exists. The zip's own index can say, and a
-- file opened by name comes straight off the disk, listing or not.

-- RageFile:Seek takes an int, and Unzip reads a zip through the same call,
-- so a zip this big could not have been unpacked at all.
local ZIP_MOST = 2147483646

-- The files in the open zip f, in stored order, as { name, bytes } with each
-- name exactly as stored; folders are left out. nil when it is not a zip
-- this can read.
local function ReadZipIndex(f)
	-- Lua is handed what RageFile reads as a string that ends at the first
	-- zero byte, and a zip's numbers are full of them; so a number is read a
	-- byte at a time, and an empty byte is a zero.
	local function Number(at, n)
		if at then f:Seek(at) end
		local value, scale = 0, 1
		for _ = 1, n do
			local s = f:ReadBytes(1)
			if s ~= "" then value = value + s:byte() * scale end
			scale = scale * 256
		end
		return value
	end
	-- whether there is a byte at offset n
	local function Has(n)
		f:Seek(n)
		f:ReadBytes(1)
		return not f:AtEOF()
	end

	-- where the file ends, to the byte: gallop up from the start, then halve
	local lo, hi = 0, 1
	while Has(hi) do
		if hi >= ZIP_MOST then return nil end
		lo, hi = hi + 1, math.min(hi * 2, ZIP_MOST)
	end
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if Has(mid) then lo = mid + 1 else hi = mid end
	end
	local size = lo
	if size < 22 then return nil end

	-- The record that ends a zip says where its index is. It is the last 22
	-- bytes unless the zip carries a comment after it, and then it is the one
	-- whose comment runs exactly to the end.
	local tail = size - 22
	f:Seek(tail)
	if f:ReadBytes(4) ~= "PK\5\6" then
		local from, seen, window = math.max(0, size - 22 - 65535), {}, ""
		f:Seek(from)
		for at = from, size - 19 do
			local s = f:ReadBytes(1)
			window = (window .. ((s ~= "") and s or "\0")):sub(-4)
			if window == "PK\5\6" then seen[#seen+1] = at - 3 end
		end
		tail = nil
		for i = #seen, 1, -1 do
			if seen[i] + 22 + Number(seen[i] + 20, 2) == size then
				tail = seen[i]
				break
			end
		end
		if not tail then return nil end
	end
	local count = Number(tail + 10, 2)
	local length = Number(tail + 12, 4)
	local start = Number(tail + 16, 4)
	-- a zip64 archive keeps the real numbers in a record of their own
	if count == 0xFFFF or length == 0xFFFFFFFF or start == 0xFFFFFFFF then
		if tail < 20 then return nil end
		f:Seek(tail - 20)
		if f:ReadBytes(4) ~= "PK\6\7" then return nil end
		local record = Number(tail - 12, 8)
		f:Seek(record)
		if f:ReadBytes(4) ~= "PK\6\6" then return nil end
		count = Number(record + 32, 8)
		length = Number(record + 40, 8)
		start = Number(record + 48, 8)
	end
	if start + length > size then return nil end

	-- Each entry is 46 bytes, then its name, extra fields and comment. A
	-- folder is a name ending in a slash or an entry marked as a folder,
	-- which is how the engine's unzip tells them apart too.
	local files = {}
	f:Seek(start)
	for _ = 1, count do
		if f:ReadBytes(4) ~= "PK\1\2" then return nil end
		f:ReadBytes(20)                 -- versions, flags, method, time, crc, packed size
		local bytes = Number(nil, 4)    -- its size unpacked
		local nameLength = Number(nil, 2)
		local more = Number(nil, 2) + Number(nil, 2)   -- extra fields, comment
		f:ReadBytes(4)                  -- disk, internal attributes
		local attributes = Number(nil, 4)
		f:ReadBytes(4)                  -- where its data starts
		local name = f:ReadBytes(nameLength)
		if more > 0 then f:ReadBytes(more) end
		local folder = name:sub(-1) == "/" or math.floor(attributes / 16) % 2 == 1
		if not folder then files[#files+1] = { name = name, bytes = bytes } end
	end
	return files
end

-- The zip at path's files, as ReadZipIndex has them, or nil.
local function ZipIndex(path)
	local f = RageFileUtil:CreateRageFile()
	if not f:Open(path, RAGEFILE_READ) then
		f:destroy()
		return nil
	end
	local ok, files = pcall(ReadZipIndex, f)
	f:Close()
	f:destroy()
	return ok and files or nil
end

-- Whether a file of the zip is on disk at path as the zip has it: there, and
-- holding something if the zip's copy does. (Removing a pack in the browser
-- empties its files and leaves them where they were.)
local function OnDisk(path, bytes)
	local f = RageFileUtil:CreateRageFile()
	local there = f:Open(path, RAGEFILE_READ)
	if there then
		if bytes > 0 then
			f:ReadBytes(1)
			there = not f:AtEOF()
		end
		f:Close()
	end
	f:destroy()
	return there
end

local SIMFILE = { ssc = true, sm = true, sma = true, dwi = true }

-- How many of the songs in the zip at zip are wholly on disk under into, and
-- how many songs it has. A song is a folder one down from the pack's with a
-- simfile in it, and it is wholly there when every file under it is. nil when
-- the zip's index cannot be read.
local function SongsLanded(zip, into)
	local files = ZipIndex(zip)
	if not files then return nil end
	local songs, order = {}, {}
	for file in ivalues(files) do
		local song, rest = file.name:match("^([^/]+/[^/]+)/(.+)$")
		if song then
			local s = songs[song]
			if not s then
				s = { files = {} }
				songs[song] = s
				order[#order+1] = song
			end
			s.files[#s.files+1] = file
			local ext = rest:match("^[^/]+%.(%w+)$")
			if ext and SIMFILE[ext:lower()] then s.simfile = true end
		end
	end
	local landed, total = 0, 0
	for song in ivalues(order) do
		local s = songs[song]
		if s.simfile then
			total = total + 1
			local whole = true
			for file in ivalues(s.files) do
				if not OnDisk(into .. file.name, file.bytes) then
					whole = false
					break
				end
			end
			if whole then landed = landed + 1 end
		end
	end
	return landed, total
end

-- Download and unpack through the engine, into whichever song folder it
-- decides on (see above). DL.Gate has already asked, when that is not the
-- player's library.
local function EngineDownload(pack, dl)
	local uuid = "dl"
	if CRYPTMAN and CRYPTMAN.GenerateRandomUUID then
		uuid = CRYPTMAN:GenerateRandomUUID()
	else
		uuid = tostring(math.floor(GetTimeSinceStart()*1000))
	end
	local zipfile = "smo_" .. uuid .. ".zip"

	local before = {}
	for dir in ivalues(FILEMAN:GetDirListing("/Songs/", true, false)) do
		before[dir] = true
	end

	-- what the answer means for the pack; the progress window hears after
	local function Settle(response)
		if response.error ~= nil then
			if ToEnumShortString(response.error) == "Cancelled" then
				state.downloads[pack.id] = nil
				return
			end
			dl.status = "error"
			dl.msg = Trouble(response, "pack download")
			Refresh()
			return
		end
		if response.statusCode ~= 200 then
			dl.status = "error"
			dl.msg = Trouble(response, "pack download")
			Refresh()
			return
		end
		local contentType = ""
		if response.headers then
			contentType = response.headers["Content-Type"] or response.headers["content-type"] or ""
		end
		if not contentType:find("zip") then
			dl.status = "error"
			dl.msg = "the download wasn't a pack - try again later"
			Refresh()
			return
		end

		-- Unzip runs synchronously; the game will hitch for a moment on
		-- large packs.  This must happen inside onResponse because the
		-- engine deletes the downloaded file when this callback returns.
		dl.status = "installing"
		local zip = "/Downloads/" .. zipfile
		local unpacked = FILEMAN:Unzip(zip, "/Songs/", 0)
		-- a pack Unzip gave up on partway is installed if its songs made it
		local landed, total
		if not unpacked then
			landed, total = SongsLanded(zip, "/Songs/")
			Trace("[Content Browser] " .. pack.name .. " stopped unpacking partway: "
				.. (landed and (landed .. " of " .. total .. " songs are in")
					or "its file list couldn't be read"))
		end
		if unpacked or (landed or 0) > 0 then
			local groups = {}
			for dir in ivalues(FILEMAN:GetDirListing("/Songs/", true, false)) do
				if not before[dir] then groups[#groups+1] = dir end
			end
			-- What a partial install says, on the pack's page and as it lands.
			-- The files left out of a pack whose every song is in sit outside
			-- its song folders: in the pack this was written for, bonus charts
			-- the game could not have played from where they sit anyway.
			if not unpacked then
				if landed < total then
					dl.shortfall = "installed " .. landed .. " of its " .. total .. " songs"
					dl.note = "Installed " .. landed .. " of " .. total .. " songs from "
						.. pack.name .. " - reload songs when you leave to play them"
				else
					dl.shortfall = "installed, but some extra files couldn't be saved"
					dl.note = "Installed " .. pack.name .. ", but some extra files couldn't"
						.. " be saved - reload songs when you leave to play it"
				end
			end
			-- a pack downloaded again lands in the folder its deletion emptied
			KeepNote("/Songs/" .. pack.name .. "/")
			dl.status = "done"
			dl.finishedAt = GetTimeSinceStart()
			dl.groups = groups
			state.needsReload = true
			state.reloadPacks = state.reloadPacks + 1
			DL.Remember(pack.name)
			-- Every pack that arrives through this browser gets a Pack.ini
			-- written for it if the download had none. It used to depend on
			-- the pack having a date, which left the undated ones with
			-- nothing declared -- and a pack with nothing declared is
			-- exactly what the installed list flags amber.
			state.autoSync[NormalizeName(pack.name)] =
				(pack.date ~= nil and pack.date ~= "") and pack.date or "installed"
			if not state.open then
				SCREENMAN:SystemMessage(dl.note
					or ("Pack installed: " .. pack.name .. " (reload songs to play)"))
			end
		else
			dl.status = "error"
			dl.msg = "it couldn't be installed"
		end
		Refresh()
	end

	-- no onProgress: DL.Measure reads how far it has got off the disk
	dl.file = "/Downloads/" .. zipfile
	dl.request = NETWORK:HttpRequest{
		url = SMO_BASE .. "/download/pack/" .. pack.id .. "/",
		downloadFile = zipfile,
		connectTimeout = 15,
		onResponse = function(response)
			dl.request = nil
			Settle(response)
			DL.Landed(pack.id)
		end,
	}
end

-- Start a download, unless one for this pack is already going or it is
-- already installed.
local function StartDownload(pack)
	if state.downloads[pack.id] and state.downloads[pack.id].status ~= "error" then
		return
	end
	-- already on disk: removing it is the only way to ask for it again
	if InLibrary(pack.name) then
		return
	end

	local dl = { status="active", cur=0, total=pack.bytes or 0, name=pack.name }
	state.downloads[pack.id] = dl
	-- queue order, so the header strip does not reshuffle itself every frame
	local queued = false
	for id in ivalues(state.dlOrder) do
		if id == pack.id then queued = true end
	end
	if not queued then state.dlOrder[#state.dlOrder+1] = pack.id end

	EngineDownload(pack, dl)
end

-- true once a completed download's new group is actually loaded in SONGMAN
-- (i.e. a song reload has happened since it was installed)
local function DownloadLoaded(dl)
	if not (dl and dl.groups) then return false end
	for group in ivalues(dl.groups) do
		if InLibrary(group) then return true end
	end
	return false
end

local function DownloadsActive()
	for _, dl in pairs(state.downloads) do
		if dl.status == "active" or dl.status == "installing" then return true end
	end
	return false
end

-- ------------------------------------------------- how far a download has got
--
-- Read off the disk, not heard from the engine. Its onProgress runs once for
-- every 16 KB that arrives, each run queued for the game's thread, and that
-- queue is emptied no faster than 32 a frame. On a fast line it fell seconds
-- behind, and the download's own answer queued at the back of it: a cancel
-- took eight seconds to land, and a pack already in waited on a bar still
-- climbing towards it.
--
-- The engine writes the zip under its own name as it arrives, so the size of
-- that file is the progress. RageFile will not say how big a file is, and
-- FILEMAN answers from a listing it keeps for thirty seconds -- but a read at
-- an offset past the end finds nothing, so galloping up from the last answer
-- and halving back finds the end in a couple of dozen seeks.

-- How much of the file at path is on disk, to within 16 KB, or nil when it
-- cannot be opened. known is a size it has already reached.
local function BytesOnDisk(path, known)
	local f = RageFileUtil:CreateRageFile()
	if not f:Open(path, RAGEFILE_READ) then
		f:destroy()
		return nil
	end
	-- whether there is a byte at offset n
	local function Has(n)
		f:Seek(n)
		f:ReadBytes(1)
		return not f:AtEOF()
	end
	local MOST = 2147483646   -- Seek takes an int
	local lo, step = math.max(0, known or 0), 262144
	local hi = math.min(lo + step, MOST)
	while hi < MOST and Has(hi) do
		lo, step = hi + 1, step * 2
		hi = math.min(lo + step, MOST)
	end
	while hi - lo > 16384 do
		local mid = math.floor((lo + hi) / 2)
		if Has(mid) then lo = mid + 1 else hi = mid end
	end
	f:Close()
	f:destroy()
	return lo
end

-- Bring each running download's count up to date. The heartbeat calls this,
-- five times a second while the browser is open.
function DL.Measure()
	for _, dl in pairs(state.downloads) do
		if dl.status == "active" and dl.file then
			-- a download made of several files in turn (a booster's songs)
			-- counts the ones already in as fileBase, and this one on top
			local base = dl.fileBase or 0
			local got = BytesOnDisk(dl.file, (dl.cur or 0) - base)
			if got and base + got > (dl.cur or 0) then
				got = base + got
				dl.cur = got
				-- SMO's listed size was wrong if the file has outgrown it,
				-- and a bar stuck full would be wrong too
				if (dl.total or 0) > 0 and got > dl.total then dl.total = 0 end
			end
		end
	end
end

-- ------------------------------------------------- the progress window
--
-- A download holds the browser until it is in, behind a window with its
-- progress and a way out.
--
-- Not by choice: the engine fetches everything it saves to disk -- packs,
-- banners, song art, preview audio -- over one connection, one file at a time
-- (every downloadFile request goes to the same client, which works through
-- them in order; on 1.3.0 a tiny download queued behind an eight-second one
-- finished at 7.7 s). So while a pack is coming in, the art and previews of
-- whatever the player moved on to would sit behind all of it, and a theme has
-- no other way to get a picture or a sound onto the disk. A browser that looks
-- broken for minutes is worse than one that says plainly it is busy.

-- Put up the window for a download. into, when given, is where it lands, for
-- saying so when that is not the usual place.
function DL.Watch(key, into)
	local dl = state.downloads[key]
	if not dl then return end
	if into then dl.into = into end
	state.dlWatch = key
	state.dlCancelArmed = nil
	if refs.heart then refs.heart:playcommand("SMOArmHeartbeat") end
	Refresh()
end

-- A watched download's answer has been dealt with. Installed or cancelled, the
-- window goes; a failure stays up, saying why, until the player puts it away.
function DL.Landed(key)
	if state.dlWatch ~= key then return end
	local dl = state.downloads[key]
	if not dl or dl.status == "done" then
		state.dlWatch, state.dlCancelArmed = nil, nil
	end
	if dl and dl.status == "done" then
		if dl.patch then
			Toast(dl.note or ("Updated " .. dl.name))
		elseif dl.single then
			Toast("Added " .. dl.name .. " - reload songs when you leave to play it")
		else
			Toast(dl.note or ("Installed " .. dl.name .. " - reload songs when you leave to play it"))
		end
	end
	Refresh()
end

-- Stop the watched download. The engine answers it as cancelled, and
-- DL.Landed takes the window down then.
function DL.CancelWatched()
	local dl = state.dlWatch and state.downloads[state.dlWatch]
	if not (dl and dl.status == "active") then return end
	dl.cancelling = true
	if dl.request then dl.request:Cancel() end
	Refresh()
end

-- ------------------------------------------------- installing one song

-- A single song, without the pack. The relay re-serves the song's folder as
-- a small real archive -- the pack's own compressed bytes behind fresh
-- headers -- because that is the one shape the engine will unzip. The zip
-- goes to /Downloads, then Unzip lands it in the singles pack for its sync.
--
-- Returns true when it started (then the read-only library, if that is why it
-- is going somewhere else, and the download's key), false and why when it
-- cannot, and nil when it stopped to ask about the library first.
function DL.StartSong(pack, song)
	local title = type(song) == "table" and song.title or nil
	local id = pack and tonumber(pack.id)
	if not (id and title and title ~= "") then return false, "no song selected" end

	local root = WebBase() .. "/api/songzip/" .. id .. "/" .. UrlEncode(title)
	if not NETWORK:IsUrlAllowed(root) then
		return false, "this needs network access - run the Content Browser installer again"
	end

	-- which singles pack it belongs in, decided here from what SMO says so
	-- that the folder named in the popup is the folder it lands in
	local smo = Sync.Smo(pack)
	local sync = (smo == "null" or smo == "0") and "NULL" or "ITG"
	local folder = "Content Browser Singles - " .. sync .. " Sync"

	local key = "song:" .. id .. ":" .. title
	for _, existing in pairs(state.downloads) do
		if existing.songKey == key and existing.status ~= "error" then
			return false, "that song is already on its way"
		end
	end

	local go, refused = DL.Gate(pack, song)
	if not go then return nil end

	local dl = {
		status = "active", cur = 0, total = 0,
		name = title, single = true, songKey = key,
		sync = sync,
	}
	state.downloads[key] = dl
	local queued = false
	for existing in ivalues(state.dlOrder) do
		if existing == key then queued = true end
	end
	if not queued then state.dlOrder[#state.dlOrder+1] = key end

	DL.singleSeq = (DL.singleSeq or 0) + 1
	local zipname = "cb-single-" .. DL.singleSeq .. ".zip"
	-- what the answer means for the song; the progress window hears after
	local function Settle(response)
		if response.error ~= nil and ToEnumShortString(response.error) == "Cancelled" then
			state.downloads[key] = nil
			return
		end
		if response.error ~= nil or response.statusCode ~= 200 then
			dl.status = "error"
			dl.msg = RelayOut(response) and RELAY_OUT_WHY
				or Trouble(response, "song download")
			Refresh()
			return
		end
		-- Unzip must run inside onResponse: the engine deletes the
		-- downloaded file when this callback returns.
		dl.status = "installing"
		local dest = "/Songs/" .. folder .. "/"
		if not FILEMAN:Unzip("/Downloads/" .. response.file, dest, 0) then
			dl.status = "error"
			dl.msg = "it couldn't be installed"
			Refresh()
			return
		end
		KeepNote(dest)

		-- The singles pack declares its sync once, so every song in it
		-- plays at the offset it was authored for. A Pack.ini of no bytes is
		-- what deleting the folder left, and declares nothing.
		if not FILEMAN:DoesFileExist(dest .. "Pack.ini")
		   or FILEMAN:GetFileSizeBytes(dest .. "Pack.ini") == 0 then
			local nl = string.char(10)
			local f = RageFileUtil:CreateRageFile()
			if f:Open(dest .. "Pack.ini", RAGEFILE_WRITE) then
				f:Write("[Group]" .. nl
					.. "# Written by the ITGmania Content Browser." .. nl
					.. "# Songs downloaded one at a time land here, grouped by the" .. nl
					.. "# sync they were authored with, so this offset is right for" .. nl
					.. "# every song in it." .. nl
					.. "Version=1" .. nl
					.. "SyncOffset=" .. sync .. nl)
				f:Close()
			end
			f:destroy()
		end

		dl.status = "done"
		dl.finishedAt = GetTimeSinceStart()
		dl.groups = { folder }
		state.needsReload = true
		state.reloadSongs = state.reloadSongs + 1
		if state.open and state.mode == "installed" then ScanInstalled() end
		if not state.open then
			SCREENMAN:SystemMessage("Song installed: " .. title .. " (reload songs to play)")
		end
		Refresh()
	end

	-- no onProgress, as for a pack: DL.Measure reads it off the disk
	dl.file = "/Downloads/" .. zipname
	dl.request = DlRequest("/api/songzip/" .. id .. "/" .. UrlEncode(title), {
		downloadFile = zipname,
		connectTimeout = 10,
		-- DL.Measure reads the file the retry writes, if there is one
		onRetry = function(name) dl.file = "/Downloads/" .. name end,
		onResponse = function(response)
			dl.request = nil
			Settle(response)
			DL.Landed(key)
		end,
	})
	return true, refused, key
end

-- ------------------------------------------------- updating an installed pack
--
-- The files a check found different or missing (PATCH, in the installed part),
-- and nothing else: the relay cuts them out of SMO's zip into a small real one
-- named from the pack's folder down, and it unzips straight over the copy here.
-- A file the player added to the pack is not in it, so it is not touched.
--
-- The game reads charts once, when it loads songs, and the quick song reload
-- only loads songs it does not have yet. So a song whose files changed is
-- reloaded here, in place -- the reload the song wheel's Ctrl+Shift+R does --
-- and only songs that are new to the pack wait for the reload on the way out.
--
-- Returns true and the download's key when it started, false and why when it
-- could not.
function DL.Patch(row, p)
	if not (row and row.dir and p and p.status == "outdated" and #p.want > 0) then
		return false, "nothing to update"
	end
	local key = "patch:" .. row.name
	local existing = state.downloads[key]
	if existing and (existing.status == "active" or existing.status == "installing") then
		return true, key
	end
	local url = WebBase() .. "/api/packpatch/" .. p.id .. "?v=" .. p.v
		.. "&f=" .. PATCH.Ranges(p.want)
	if not NETWORK:IsUrlAllowed(url) then
		return false, "this needs network access - run the Content Browser installer again"
	end

	-- the offsets this copy plays at, read before the unzip writes over them
	local plan = PATCH.SyncPlan(p)

	DL.patchSeq = (DL.patchSeq or 0) + 1
	local zipname = "cb-patch-" .. DL.patchSeq .. ".zip"
	local dl = {
		status = "active", cur = 0, total = p.bytes, name = row.name,
		patch = true, file = "/Downloads/" .. zipname,
	}
	state.downloads[key] = dl
	local queued = false
	for id in ivalues(state.dlOrder) do
		if id == key then queued = true end
	end
	if not queued then state.dlOrder[#state.dlOrder+1] = key end

	local function Settle(response)
		if response.error ~= nil and ToEnumShortString(response.error) == "Cancelled" then
			state.downloads[key] = nil
			return
		end
		if response.error ~= nil or response.statusCode ~= 200 then
			dl.status = "error"
			if response.statusCode == 409 then
				-- the zip on SMO was replaced after the check: look again
				state.patches[row.name] = nil
				dl.msg = "The pack changed on stepmaniaonline.net since it was checked."
					.. " It is being checked again."
			elseif response.statusCode == 413 then
				dl.msg = "This update is most of the pack. Remove the pack from"
					.. " the Installed tab and download it again instead."
			elseif RelayOut(response) then
				dl.msg = RELAY_OUT_WHY
			else
				dl.msg = Trouble(response, "pack update")
			end
			Refresh()
			return
		end

		dl.status = "installing"
		if not FILEMAN:Unzip("/Downloads/" .. response.file, row.dir, p.strip or 0) then
			dl.status = "error"
			dl.msg = "it couldn't be installed"
			Refresh()
			return
		end

		-- SMO's simfiles carry SMO's sync; the songs they replace or join
		-- go back to this copy's before anything loads them
		local kept = PATCH.KeepSync(row.dir, plan)

		-- Twice each, on purpose. ReloadFromSongDir deletes the song's cache
		-- entry through a directory listing it only refreshes afterwards, and
		-- the entry was written after that listing was read -- so the delete
		-- misses, the stale entry is loaded straight back, and the song reads
		-- exactly as it did. The first call's refresh is what lets the second
		-- one's delete land. (Seen in the engine: one call left a changed
		-- #TITLE as it was; the second applied it.)
		local reloaded = 0
		for song in ivalues(SONGMAN:GetSongsInGroup(row.name)) do
			local folder = (song:GetSongDir() or ""):match("([^/]+)/*$")
			if folder and p.folders[folder:lower()] then
				if pcall(function() song:ReloadFromSongDir() song:ReloadFromSongDir() end) then
					reloaded = reloaded + 1
				end
			end
		end
		local note = "Updated " .. row.name .. ": " .. #p.want
			.. (#p.want == 1 and " file" or " files")
		if kept > 0 then
			note = note .. ", kept at your sync"
		end
		if p.songs > 0 then
			-- the songs that are new to it, only a song reload can load
			state.needsReload = true
			state.reloadSongs = state.reloadSongs + p.songs
			note = note .. " - reload songs when you leave for the new songs"
		end
		dl.note = note
		dl.reloaded = reloaded
		dl.status = "done"
		dl.finishedAt = GetTimeSinceStart()
		state.patches[row.name] = { status = "current", id = p.id, v = p.v }
		Refresh()
	end

	dl.request = DlRequest("/api/packpatch/" .. p.id .. "?v=" .. p.v .. "&f=" .. PATCH.Ranges(p.want), {
		downloadFile = zipname,
		connectTimeout = 15,
		onRetry = function(name) dl.file = "/Downloads/" .. name end,
		onResponse = function(response)
			dl.request = nil
			Settle(response)
			DL.Landed(key)
		end,
	})
	return true, key
end

-- "Get this song", with what happened said out loud. The folder is named up
-- front because it is where to look afterwards.
function DL.AskSong(pack, song)
	-- after "started", the second answer is the read-only library if there
	-- is one; after "cannot", it is why
	local ok, more, key = DL.StartSong(pack, song)
	if ok then
		PlaySfx("start")
		-- the singles pack it joins is named, because that is where to look
		DL.Watch(key, more and DL.InsteadWords(more) or Sync.SinglesFolder(pack))
	elseif ok == nil then
		PlaySfx("start")   -- the library dialog is up, and asks the rest
	else
		PlaySfx("invalid")
		Toast(tostring(more))
	end
end

function DL.Forget(pack)
	if not (pack and pack.id) then return end
	state.downloads[pack.id] = nil
	for index = #state.dlOrder, 1, -1 do
		if state.dlOrder[index] == pack.id then
			table.remove(state.dlOrder, index)
		end
	end
	state.dlRows = DL.Rows()
end

function DL.Ask(pack)
	if not pack then
		PlaySfx("invalid")
		return
	end
	local dl = state.downloads[pack.id]
	if InLibrary(pack.name) then
		PlaySfx("invalid")
		Toast(pack.name .. " is already in your library"
			.. " - remove it from the Installed tab first")
	elseif dl and (dl.status == "active" or dl.status == "installing") then
		-- still coming in from before: back to its window
		PlaySfx("start")
		DL.Watch(pack.id)
	elseif dl and dl.status == "done" then
		PlaySfx("invalid")
		Toast(DownloadLoaded(dl) and "Already installed"
			or "Already installed - reload songs to play it")
	elseif not (LO.SpaceFor(pack)) then
		-- Refused rather than warned. A download that runs the disk out takes
		-- the rest of the library down with it -- a half-written unzip, a
		-- Preferences.ini the engine cannot save -- and the pack is still there
		-- to fetch once there is room.
		PlaySfx("invalid")
		local _, why = LO.SpaceFor(pack)
		Toast(why or "Not enough room on the drive for this pack")
	else
		local go, refused = DL.Gate(pack)
		PlaySfx("start")
		if not go then return end   -- the library dialog takes it from here
		StartDownload(pack)
		-- where it lands is said when it is not the player's library
		DL.Watch(pack.id, refused and DL.InsteadWords(refused) or nil)
	end
end

-- -----------------------------------------------------------------------
-- What the parts after this one use.

CB.DownloadLoaded  = DownloadLoaded
CB.DownloadsActive = DownloadsActive
CB.StartDownload   = StartDownload
