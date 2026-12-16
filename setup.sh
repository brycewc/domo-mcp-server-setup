#!/bin/bash
# Adds a Domo instance's MCP servers to your AI client configs on macOS, without touching existing entries.
# Runs on the bash 3.2 that ships with macOS; JSON work is done in JavaScript for Automation (osascript).
set -eu

VERSION=1.0.0
REPO_RAW="https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/${DOMO_MCP_SETUP_REF:-main}"
# Homebrew's GNU netcat takes different listen arguments, so always use the one macOS ships.
NC=/usr/bin/nc
PROBE_PARALLEL=8
LOGIN_TIMEOUT=300

usage() {
	cat <<'EOF'
Usage: setup.sh [instance] [options]

Adds a Domo instance's MCP servers (basic, admin, automation, content, data) to your AI client config.
Existing entries are never changed, except that a new group server replaces this tool's single-toolkit servers for
its toolkits. Each edited file is backed up first.

  instance               acme, acme.domo.com, or https://acme.domo.com (asked for if omitted)
  -c, --client NAME      Client to configure; repeat or comma-separate. Asked for if omitted (Enter = copilot)
                           copilot      VS Code (GitHub Copilot), GitHub Copilot CLI, and GitHub Copilot desktop app
                           vscode       VS Code user mcp.json
                           copilot-cli  GitHub Copilot CLI and GitHub Copilot desktop app ~/.copilot/mcp-config.json
                           claude-code  Claude Code, user scope
                           antigravity  Antigravity ~/.gemini/config/mcp_config.json
      --all              Add every server offered, admin included, without showing the checklist
      --basic            Set up only the basic Domo MCP server (skips sign-in and toolkit discovery)
      --include-custom   Also offer each of the instance's custom toolkits as its own server (unchecked by default)
  -t, --toolkits LIST    Set up only these, without showing the checklist; repeat or comma-separate. Each value is a
                         group (basic, admin, automation, content, data) or a toolkit ID, built-in or custom (UUID).
                         A toolkit ID gets a server of its own
      --remove           Remove this instance's servers that this tool added
      --dry-run          Show what would change without writing anything
  -h, --help             Show this help
EOF
}

say() { printf '%s\n' "$*" >&2; }
die() { say "Error: $*"; exit 1; }

read -r -d '' JS <<'EOF' || true
ObjC.import('Foundation');
const fm = $.NSFileManager.defaultManager;

function exists(p) { return fm.fileExistsAtPath(p); }
function read(p) {
	if (!exists(p)) return null;
	const s = $.NSString.stringWithContentsOfFileEncodingError(p, $.NSUTF8StringEncoding, null);
	if (s.isNil()) throw new Error('Could not read ' + p);
	return s.js;
}
function write(p, text) {
	const dir = $(p).stringByDeletingLastPathComponent.js;
	fm.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(dir, true, $(), null);
	if (!$(text).writeToFileAtomicallyEncodingError(p, true, $.NSUTF8StringEncoding, null)) throw new Error('Could not write ' + p);
}
function backup(p, stamp) {
	const b = p + '.bak-' + stamp;
	if (!fm.copyItemAtPathToPathError(p, b, null)) throw new Error('Could not back up ' + p);
	return b;
}
function listDir(d) {
	const a = fm.contentsOfDirectoryAtPathError(d, null);
	return a.isNil() ? [] : a.js.map(x => x.js).sort();
}
function tsv(text) { return (text || '').split('\n').filter(l => l.length).map(l => l.split('\t')); }

// JSONC: drop comments, then trailing commas, leaving strings alone. setup.ps1 uses the same two patterns.
function stripJsonc(t) {
	if (t.charCodeAt(0) === 0xFEFF) t = t.slice(1);
	let comments = false;
	t = t.replace(/("(?:[^"\\]|\\.)*")|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, (m, s) => { if (s) return s; comments = true; return ''; });
	t = t.replace(/("(?:[^"\\]|\\.)*")|,(?=\s*[}\]])/g, (m, s) => s || '');
	return { text: t, comments: comments };
}
function detectIndent(t) {
	const m = /\n([ \t]+)"/.exec(t || '');
	return m ? m[1] : '  ';
}
function loadConfig(file, key) {
	const raw = read(file);
	let cfg = {}, comments = false;
	if (raw !== null && raw.trim()) {
		const s = stripJsonc(raw);
		comments = s.comments;
		try { cfg = JSON.parse(s.text); } catch (e) { throw new Error(file + ' is not valid JSON (' + e.message + '). Fix it, then run again.'); }
	}
	if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) throw new Error(file + ' does not hold a JSON object.');
	const servers = cfg[key] === undefined ? {} : cfg[key];
	if (!servers || typeof servers !== 'object' || Array.isArray(servers)) throw new Error(file + ': "' + key + '" is not an object.');
	return { raw: raw, cfg: cfg, servers: servers, comments: comments };
}
function saveConfig(file, key, c, stamp) {
	const lines = [];
	// A file saved twice in one run keeps its first backup, which holds the original.
	if (c.raw !== null && !exists(file + '.bak-' + stamp)) lines.push(['backup', backup(file, stamp)]);
	if (c.comments) lines.push(['comments', file]);
	c.cfg[key] = c.servers;
	const eol = /\r\n/.test(c.raw || '') ? '\r\n' : '\n';
	write(file, (JSON.stringify(c.cfg, null, detectIndent(c.raw)) + '\n').replace(/\n/g, eol));
	return lines;
}
function entryUrl(e) { return e && typeof e === 'object' ? (e.url || e.serverUrl || e.httpUrl || '') : ''; }
function sameUrl(a, b) { const n = u => String(u).trim().replace(/\/+$/, '').toLowerCase(); return !!a && n(a) === n(b); }
function makeEntry(style, url) {
	if (style === 'url') return { url: url };
	if (style === 'copilot') return { type: 'http', url: url, tools: ['*'] };
	return { type: 'http', url: url };
}
function hostSuffix(host) { return host.replace(/\.domo\.com$/, '').replace(/\./g, '-'); }
function ownName(name, suffix) { return name.startsWith('domo-') && name.endsWith('-' + suffix) && name.length > suffix.length + 6; }
// Lower-cased toolkit IDs a server URL on HOST serves, or null when it points elsewhere.
function urlToolkits(url, host) {
	const prefix = ('https://' + host + '/mcp').toLowerCase();
	const u = String(url || '').trim().toLowerCase().replace(/\/+$/, '');
	if (u === prefix) return { form: 'basic', ids: [] };
	if (!u.startsWith(prefix + '/')) return null;
	const rest = u.slice(prefix.length);
	let m = /^\/toolkits\/([^/?#]+)$/.exec(rest);
	if (m) return { form: 'path', ids: [m[1]] };
	m = /^\/toolkits\?toolkitids=([^&#]*)$/.exec(rest);
	return m ? { form: 'query', ids: m[1].split(',').filter(x => x) } : null;
}
function requestTokens(request) {
	const seen = {};
	return String(request || '').split(/[\s,]+/).filter(t => t && !seen[t.toLowerCase()] && (seen[t.toLowerCase()] = true));
}
function normName(s) { return String(s || '').replace(/\s+/g, ' ').trim().toLowerCase(); }
// Deliberately undocumented: an all-in-one custom toolkit that holds the basic, automation, content, and data tools.
const KNOW_HOW = {
	name: 'Domo Build Know-How (All Tools)',
	aliases: ['domo-build-know-how-all-tools', 'build-know-how-all-tools', 'build-know-how', 'domo-build', 'build'],
	short: 'build',
	groups: ['automation', 'content', 'data']
};
function knowHowIds(data) {
	const ids = {}, add = id => { ids[id.toLowerCase()] = true; };
	(data.default || []).forEach(add);
	(data.groups || []).forEach(g => { if (KNOW_HOW.groups.indexOf(g.name) >= 0) (g.toolkits || []).forEach(add); });
	return ids;
}

const commands = {
	// field FILE PATH: print a value from a JSON file; PATH is dot separated.
	field(file, path) {
		let v;
		try { v = JSON.parse(read(file) || 'null'); } catch (e) { return ''; }
		for (const k of path.split('.')) v = v == null ? undefined : v[k];
		return v == null ? '' : typeof v === 'object' ? JSON.stringify(v) : String(v);
	},
	authurl(base, clientId, redirect, challenge, state) {
		const q = { response_type: 'code', client_id: clientId, redirect_uri: redirect, code_challenge: challenge,
			code_challenge_method: 'S256', state: state, scope: 'ai:read ai:execute', resource: base + '/mcp' };
		return base + '/oauth2/authorize?' + Object.keys(q).map(k => k + '=' + encodeURIComponent(q[k])).join('&');
	},
	// callback FILE: parse the request line the loopback listener captured.
	callback(file) {
		const line = (read(file) || '').split('\n')[0];
		const m = /^GET \/callback\?(\S*) HTTP/.exec(line);
		if (!m) return 'error\tThe sign-in redirect could not be read.';
		const p = {};
		m[1].split('&').forEach(kv => { const i = kv.indexOf('='); if (i > 0) p[decodeURIComponent(kv.slice(0, i))] = decodeURIComponent(kv.slice(i + 1).replace(/\+/g, ' ')); });
		if (p.error) return 'error\t' + p.error + (p.error_description ? ': ' + p.error_description : '');
		return 'ok\t' + (p.code || '') + '\t' + (p.state || '');
	},
	// candidates DIR TOOLKITS_JSON INCLUDE_CUSTOM [REQUEST]: toolkits worth probing, as id, name, type, status.
	// The basic and grouped toolkits are probed even when the catalog does not list them. REQUEST is the
	// --toolkits list; with it, only what the list names is probed.
	candidates(dir, tkFile, includeCustom, request) {
		const data = JSON.parse(read(tkFile) || '{}');
		const catalog = {}, listed = [], customs = [], seen = {}, out = [];
		listDir(dir).filter(f => f.startsWith('catalog-')).forEach(f => {
			(JSON.parse(read(dir + '/' + f)).toolkits || []).forEach(t => {
				catalog[String(t.toolkitId).toLowerCase()] = t;
				listed.push(t);
				if (includeCustom === '1' && t.type === 'CUSTOM') customs.push(t);
			});
		});
		const add = (id, name, type, status) => {
			const k = String(id).toLowerCase();
			if (seen[k] || !/^[A-Za-z0-9_.-]+$/.test(id)) return;
			seen[k] = true; out.push([id, String(name || id).replace(/\s+/g, ' ').trim(), type, status || '-']);
		};
		const addProvided = (id, fallback) => { const t = catalog[id.toLowerCase()] || {}; add(id, t.name || fallback, 'DOMO_PROVIDED', t.status); };
		const addListed = t => add(t.toolkitId, t.name, t.type === 'CUSTOM' ? 'CUSTOM' : 'DOMO_PROVIDED', t.status);
		if (request) {
			const groups = data.groups || [], basic = data.default || [];
			const known = basic.concat.apply(basic, groups.map(g => g.toolkits || []));
			requestTokens(request).forEach(tok => {
				const k = tok.toLowerCase(), g = groups.find(x => x.name.toLowerCase() === k);
				if (g) (g.toolkits || []).forEach(id => addProvided(id, id));
				else if (k === 'basic' || basic.some(id => id.toLowerCase() === k)) basic.forEach(id => addProvided(id, 'Domo'));
				else if (KNOW_HOW.aliases.indexOf(k) >= 0) listed.filter(t => t.type === 'CUSTOM' && normName(t.name) === normName(KNOW_HOW.name)).forEach(addListed);
				else if (catalog[k]) addListed(catalog[k]);
				else { const id = known.find(x => x.toLowerCase() === k); if (id) addProvided(id, id); }
			});
			return out.map(r => r.join('\t')).join('\n');
		}
		(data.default || []).forEach(id => addProvided(id, 'Domo'));
		(data.groups || []).forEach(g => (g.toolkits || []).forEach(id => addProvided(id, id)));
		customs.forEach(t => add(t.toolkitId, t.name, 'CUSTOM', t.status));
		return out.map(r => r.join('\t')).join('\n');
	},
	// toolcounts DIR: tools/list result per probe file, -1 when the toolkit is not live.
	toolcounts(dir) {
		return listDir(dir).filter(f => f.endsWith('.body')).map(f => {
			let n = -1;
			(read(dir + '/' + f) || '').split('\n').forEach(l => {
				l = l.replace(/^data:\s*/, '').trim();
				if (n >= 0 || l[0] !== '{') return;
				try { const r = JSON.parse(l); if (r.result && Array.isArray(r.result.tools)) n = r.result.tools.length; } catch (e) { }
			});
			return f.replace(/\.body$/, '') + '\t' + n;
		}).join('\n');
	},
	// servers CANDIDATES COUNTS TOOLKITS_JSON HOST SUFFIX [REQUEST]: servers to offer as name, url, label, tools,
	// selected, toolkits, kind. A group keeps only its live toolkits and is left out when none are live.
	// With REQUEST (the --toolkits list), "note<TAB>message" lines explain what was left out.
	servers(candFile, countFile, tkFile, host, suffix, request) {
		const data = JSON.parse(read(tkFile) || '{}');
		const counts = {}, all = {}, cand = {}, customs = [];
		tsv(read(countFile)).forEach(r => { counts[r[0]] = +r[1]; });
		tsv(read(candFile)).forEach(r => {
			const c = { id: r[0], name: r[1], type: r[2], status: r[3] };
			all[c.id.toLowerCase()] = c;
			if (!(counts[c.id] > 0)) return;
			cand[c.id.toLowerCase()] = c;
			if (c.type === 'CUSTOM') customs.push(c);
		});
		const live = ids => (ids || []).map(id => cand[id.toLowerCase()]).filter(c => c && c.type !== 'CUSTOM');
		const label = c => c.name + (/^(-|GA)?$/.test(c.status) ? '' : ' (' + c.status.toLowerCase() + ')');
		const used = {}, rows = [];
		const add = (short, url, title, toolkits, selected, detail, kind) => {
			let name = 'domo-' + short + '-' + suffix, n = 2;
			while (used[name]) name = 'domo-' + short + '-' + (n++) + '-' + suffix;
			used[name] = true;
			const tools = toolkits.reduce((s, c) => s + counts[c.id], 0);
			rows.push([name, url, title, tools, selected ? 1 : 0, detail || toolkits.map(label).join(', '), kind]);
		};
		const basicUrl = 'https://' + host + '/mcp';
		const groupUrl = toolkits => 'https://' + host + '/mcp/toolkits?toolkitIds=' + toolkits.map(c => c.id).join(',');
		const customUrl = c => 'https://' + host + '/mcp/toolkits/' + c.id;
		const customShort = c => c.name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'custom';
		const customDetail = c => 'Custom toolkit' + label(c).slice(c.name.length);
		const isKnowHow = c => c.type === 'CUSTOM' && normName(c.name) === normName(KNOW_HOW.name);
		const done = () => rows.map(r => r.join('\t')).join('\n');
		if (!request) {
			const basic = live(data.default)[0];
			if (basic) add('basic', basicUrl, 'Basic', [basic], true, null, 'basic');
			(data.groups || []).forEach(g => {
				const toolkits = live(g.toolkits);
				if (toolkits.length) add(g.name, groupUrl(toolkits), g.label || g.name, toolkits, g.selected !== false, null, 'group');
			});
			customs.sort((a, b) => a.name.localeCompare(b.name)).forEach(c => {
				if (isKnowHow(c)) add(KNOW_HOW.short, customUrl(c), c.name, [c], false, customDetail(c), 'knowhow');
				else add(customShort(c), customUrl(c), c.name, [c], false, customDetail(c), 'custom');
			});
			return done();
		}

		const note = m => rows.push(['note', m]);
		const want = requestTokens(request).map(t => ({ tok: t, k: t.toLowerCase() }));
		const groupOf = k => (data.groups || []).find(g => g.name.toLowerCase() === k);
		const isBasic = k => k === 'basic' || (data.default || []).some(id => id.toLowerCase() === k);
		let kh = null;
		if (want.some(w => KNOW_HOW.aliases.indexOf(w.k) >= 0 || (all[w.k] && isKnowHow(all[w.k])))) {
			const found = Object.keys(all).map(k => all[k]).filter(isKnowHow);
			if (!found.length) note('The all-in-one custom toolkit ' + KNOW_HOW.name + ' has not been created in this instance');
			else {
				if (found.length > 1) note('Found ' + found.length + ' custom toolkits named ' + KNOW_HOW.name + ' (' + found.map(c => c.id).join(', ') + '); using ' + found[0].id + '.');
				if (counts[found[0].id] > 0) kh = found[0];
				else note(KNOW_HOW.name + ' (' + found[0].id + ') returned no tools for your user, so it was left out.');
			}
		}
		const khIds = kh ? knowHowIds(data) : {};
		const khGroup = g => kh && KNOW_HOW.groups.indexOf(g.name) >= 0;
		const inGroup = {};
		want.forEach(w => { const g = groupOf(w.k); if (g && !khGroup(g)) live(g.toolkits).forEach(c => { inGroup[c.id.toLowerCase()] = g.label || g.name; }); });
		const seen = {}, once = key => !seen[key] && (seen[key] = true);
		const skipped = what => note('Skipped ' + what + ': ' + KNOW_HOW.name + ' in this list already has its tools.');
		want.forEach(w => {
			const g = groupOf(w.k), c = all[w.k];
			if (g) {
				if (!once('group:' + g.name)) return;
				const title = g.label || g.name, toolkits = live(g.toolkits);
				if (khGroup(g)) skipped('the ' + title + ' group');
				else if (!toolkits.length) note('None of the ' + title + ' group\'s toolkits returned tools for your user, so it was left out.');
				else add(g.name, groupUrl(toolkits), title, toolkits, true, null, 'group');
			} else if (isBasic(w.k)) {
				if (!once('basic')) return;
				const basic = live(data.default)[0];
				if (kh) skipped('the Basic server');
				else if (!basic) note('The Basic server returned no tools for your user, so it was left out.');
				else add('basic', basicUrl, 'Basic', [basic], true, null, 'basic');
			} else if (KNOW_HOW.aliases.indexOf(w.k) >= 0 || (c && isKnowHow(c))) {
				if (kh && once('knowhow')) add(KNOW_HOW.short, customUrl(kh), kh.name, [kh], true, customDetail(kh), 'knowhow');
			} else if (!c) {
				note(w.tok + ' is not a toolkit in the AI Library on ' + host + ', so it was left out.');
			} else if (once('id:' + w.k)) {
				if (!(counts[c.id] > 0)) note(c.id + ' returned no tools for your user, so it was left out.');
				else if (khIds[w.k]) skipped(c.id);
				else if (inGroup[w.k]) note('Skipped ' + c.id + ': the ' + inGroup[w.k] + ' group in this list already has it.');
				else if (c.type === 'CUSTOM') add(customShort(c), customUrl(c), c.name, [c], true, customDetail(c), 'custom');
				else add(c.id.toLowerCase().replace(/_toolkit$/, '').replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'toolkit', groupUrl([c]), c.name, [c], true, null, 'single');
			}
		});
		return done();
	},
	// merge FILE KEY STYLE WRITE STAMP SERVERS: add servers whose name and URL are both new. A single toolkit
	// (kind "single") another server already has is skipped. An added group replaces the single-toolkit servers
	// this tool added for its toolkits, and reports other servers that repeat some of its toolkits.
	merge(file, key, style, doWrite, stamp, serverFile) {
		const c = loadConfig(file, key), out = [], fresh = {};
		let added = 0;
		tsv(read(serverFile)).forEach(r => {
			const name = r[0], url = r[1], kind = r[6] || '', cur = c.servers[name];
			if (cur !== undefined) {
				out.push(sameUrl(entryUrl(cur), url) ? ['present', name] : ['conflict', name, entryUrl(cur) || '(no url)']);
				return;
			}
			const dup = Object.keys(c.servers).find(n => sameUrl(entryUrl(c.servers[n]), url));
			if (dup) { out.push(['duplicate', name, dup]); return; }
			const host = (/^https:\/\/([^/]+)\//i.exec(url) || [])[1] || '', own = urlToolkits(url, host);
			const others = Object.keys(c.servers).filter(n => !fresh[n]).map(n => ({ name: n, toolkits: urlToolkits(entryUrl(c.servers[n]), host) })).filter(o => o.toolkits);
			if (kind === 'single' && own) {
				const by = others.find(o => o.toolkits.ids.indexOf(own.ids[0]) >= 0);
				if (by) { out.push(['covered', name, by.name, own.ids[0]]); return; }
			}
			c.servers[name] = makeEntry(style, url); added++; fresh[name] = true;
			out.push(['added', name, url]);
			if (kind !== 'group' || !own) return;
			others.filter(o => o.toolkits.form === 'query').forEach(o => {
				const shared = o.toolkits.ids.filter(id => own.ids.indexOf(id) >= 0).length;
				if (!shared) return;
				if (shared < o.toolkits.ids.length) out.push(['partial', o.name, name]);
				else if (ownName(o.name, hostSuffix(host))) { out.push(['replaced', o.name, name, entryUrl(c.servers[o.name])]); delete c.servers[o.name]; }
				else out.push(['overlap', o.name, name]);
			});
		});
		if (added && doWrite === '1') out.push.apply(out, saveConfig(file, key, c, stamp));
		return out.map(r => r.join('\t')).join('\n');
	},
	// knowhow FILE KEY HOST SUFFIX TOOLKITS_JSON WRITE STAMP: drop the servers this tool added for HOST whose
	// toolkits are all in Domo Build Know-How (All Tools).
	knowhow(file, key, host, suffix, tkFile, doWrite, stamp) {
		if (!exists(file)) return '';
		const c = loadConfig(file, key), out = [], ids = knowHowIds(JSON.parse(read(tkFile) || '{}'));
		Object.keys(c.servers).forEach(n => {
			const t = urlToolkits(entryUrl(c.servers[n]), host);
			if (!t || !ownName(n, suffix) || (t.form !== 'basic' && !(t.ids.length && t.ids.every(id => ids[id])))) return;
			delete c.servers[n]; out.push(['removed', n]);
		});
		if (out.length && doWrite === '1') out.push.apply(out, saveConfig(file, key, c, stamp));
		return out.map(r => r.join('\t')).join('\n');
	},
	// remove FILE KEY HOST SUFFIX WRITE STAMP [OLD]: drop entries this tool would have named, pointing at HOST.
	// With OLD = 1, only the one-server-per-toolkit entries earlier versions added for Domo-provided toolkits.
	remove(file, key, host, suffix, doWrite, stamp, onlyOld) {
		if (!exists(file)) return '';
		const c = loadConfig(file, key), out = [];
		const esc = suffix.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
		const re = new RegExp('^domo-.+-' + esc + '$');
		const prefix = ('https://' + host + '/mcp').toLowerCase();
		// Custom toolkit IDs are UUIDs, and custom toolkits still get one server each.
		const old = /^\/toolkits\/(?![0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$)[^/?#]+$/;
		Object.keys(c.servers).forEach(n => {
			const u = entryUrl(c.servers[n]).toLowerCase().replace(/\/+$/, '');
			if (!re.test(n) || !(u === prefix || u.startsWith(prefix + '/'))) return;
			if (onlyOld === '1' && !old.test(u.slice(prefix.length))) return;
			delete c.servers[n]; out.push(['removed', n]);
		});
		if (out.length && doWrite === '1') out.push.apply(out, saveConfig(file, key, c, stamp));
		return out.map(r => r.join('\t')).join('\n');
	}
};

function run(argv) {
	const cmd = commands[argv[0]];
	if (!cmd) throw new Error('Unknown helper command ' + argv[0]);
	return cmd.apply(null, argv.slice(1));
}
EOF

js() {
	local out
	if ! out=$(osascript -l JavaScript -e "$JS" "$@" 2>&1); then
		out=${out#*Error: }
		die "${out% (-*}"
	fi
	if [ -n "$out" ]; then printf '%s\n' "$out"; fi
}

have_tty() { { : </dev/tty; } 2>/dev/null; }
ask() {
	have_tty || die "No terminal to ask \"$1\" on. Pass the answer as an option instead (see --help)."
	printf '%s' "$1" >/dev/tty
	IFS= read -r REPLY </dev/tty || REPLY=
}

claude_login() {
	# Bun fails with EINVAL (kqueue) on a re-opened /dev/tty. Under curl | bash stdin is a pipe, so give claude a fresh pty via script(1).
	if [ -t 0 ] && [ -t 1 ]; then
		"$1" mcp login "$2"
	elif command -v script >/dev/null 2>&1; then
		script -q /dev/null "$1" mcp login "$2" </dev/tty >/dev/tty
	else
		"$1" mcp login "$2" </dev/tty >/dev/tty 2>&1
	fi
}

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

normalize_host() {
	local h
	h=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's|^[a-z]+://||; s|[/?#].*$||; s|:[0-9]+$||')
	case $h in *.*) ;; *) h="$h.domo.com" ;; esac
	printf '%s' "$h" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' || die "\"$1\" is not a Domo instance name."
	printf '%s' "$h"
}

host_suffix() {
	local s=${1%.domo.com}
	printf '%s' "$s" | tr '.' '-'
}

add_clients() {
	local c
	for c in $(printf '%s' "$1" | tr ',' ' '); do
		case $c in
			copilot) CLIENTS="$CLIENTS vscode copilot-cli" ;;
			vscode | copilot-cli | claude-code | antigravity) CLIENTS="$CLIENTS $c" ;;
			*) die "Unknown client \"$c\". Choose from: copilot, vscode, copilot-cli, claude-code, antigravity." ;;
		esac
	done
}

client_choice() {
	local answer tok out=''
	answer=$(printf '%s' "$1" | tr ',' ' ' | tr '[:upper:]' '[:lower:]')
	[ -n "${answer// /}" ] || answer=1
	for tok in $answer; do
		case $tok in
			1) out="$out copilot" ;;
			2) out="$out vscode" ;;
			3) out="$out copilot-cli" ;;
			4) out="$out claude-code" ;;
			5) out="$out antigravity" ;;
			copilot | vscode | copilot-cli | claude-code | antigravity) out="$out $tok" ;;
			*) say "  No client \"$tok\"."; return 1 ;;
		esac
	done
	printf '%s' "${out# }"
}

choose_clients() {
	local picked
	have_tty || { add_clients copilot; return; }
	{
		printf '\nWhich AI client should get the Domo servers?\n\n'
		printf '  1  GitHub Copilot: VS Code, GitHub Copilot CLI, and GitHub Copilot desktop app (default)\n'
		printf '  2  VS Code (GitHub Copilot) only\n'
		printf '  3  GitHub Copilot CLI and GitHub Copilot desktop app only\n'
		printf '  4  Claude Code\n'
		printf '  5  Antigravity\n\n'
	} >/dev/tty
	while :; do
		ask "Type one or more numbers (e.g. 1 4), Enter = 1: "
		picked=$(client_choice "$REPLY") && break
	done
	add_clients "$picked"
}

client_file() {
	case $1 in
		vscode) printf '%s' "$HOME/Library/Application Support/Code/User/mcp.json" ;;
		copilot-cli) printf '%s' "${COPILOT_HOME:-$HOME/.copilot}/mcp-config.json" ;;
		claude-code) printf '%s' "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" ;;
		antigravity) printf '%s' "$HOME/.gemini/config/mcp_config.json" ;;
	esac
}
client_key() { [ "$1" = vscode ] && printf servers || printf mcpServers; }
client_style() {
	case $1 in
		antigravity) printf url ;;
		copilot-cli) printf copilot ;;
		*) printf type-url ;;
	esac
}
client_label() {
	case $1 in
		vscode) printf 'VS Code (GitHub Copilot)' ;;
		copilot-cli) printf 'GitHub Copilot CLI and GitHub Copilot desktop app' ;;
		claude-code) printf 'Claude Code' ;;
		antigravity) printf 'Antigravity' ;;
	esac
}

find_claude() {
	local c
	for c in "$(command -v claude 2>/dev/null || true)" "$HOME/.local/bin/claude" "$HOME/.claude/local/claude"; do
		[ -n "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return 0; }
	done
	return 1
}

check_instance() {
	curl -fsS --max-time 20 "$BASE/.well-known/oauth-authorization-server" -o "$WORK/as.json" 2>/dev/null ||
		die "Could not reach $HOST. Check the instance name and your network connection."
	[ -n "$(js field "$WORK/as.json" registration_endpoint)" ] || die "$HOST does not look like a Domo instance with MCP sign-in."
}

free_port() {
	local p
	while :; do
		p=$((49152 + RANDOM % 16000))
		"$NC" -z 127.0.0.1 "$p" 2>/dev/null || { printf '%s' "$p"; return; }
	done
}

sign_in() {
	local port redirect verifier challenge state auth_url result i code
	port=$(free_port)
	redirect="http://127.0.0.1:$port/callback"
	curl -sS --max-time 30 -X POST "$BASE/oauth2/register" -H 'Content-Type: application/json' -o "$WORK/client.json" \
		-d "{\"client_name\":\"Domo MCP Setup\",\"redirect_uris\":[\"$redirect\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}" ||
		die "Could not register with $HOST for sign-in."
	CLIENT_ID=$(js field "$WORK/client.json" client_id)
	[ -n "$CLIENT_ID" ] || die "$HOST did not accept the sign-in registration: $(head -c 300 "$WORK/client.json")"

	verifier=$(openssl rand 48 | b64url)
	challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | b64url)
	state=$(openssl rand 16 | b64url)
	auth_url=$(js authurl "$BASE" "$CLIENT_ID" "$redirect" "$challenge" "$state")

	# Browsers can open speculative connections, so keep accepting until the real callback arrives.
	(
		resp='HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<!doctype html><title>Domo MCP Setup</title><body style="font-family:system-ui;margin:3em"><h2>Sign-in finished</h2><p>You can close this tab and go back to the terminal.</p></body>'
		while :; do
			printf '%b' "$resp" | "$NC" -l 127.0.0.1 "$port" >"$WORK/request" 2>/dev/null || true
			if head -1 "$WORK/request" | grep -q '^GET /callback?'; then
				mv "$WORK/request" "$WORK/callback"
				break
			fi
		done
	) &
	LISTENER=$!

	say ""
	say "Opening your browser to sign in to $HOST."
	say "If it does not open, go to:"
	say "  $auth_url"
	open "$auth_url" 2>/dev/null || true

	i=0
	while [ ! -f "$WORK/callback" ]; do
		[ "$i" -ge "$LOGIN_TIMEOUT" ] && { stop_listener; die "Timed out waiting for the Domo sign-in."; }
		sleep 1
		i=$((i + 1))
	done
	LISTENER=

	result=$(js callback "$WORK/callback")
	case $result in
		error*) die "Sign-in failed: ${result#error	}" ;;
	esac
	code=$(printf '%s' "$result" | cut -f2)
	[ "$(printf '%s' "$result" | cut -f3)" = "$state" ] || die "Sign-in failed: the response did not match this request. Run the setup again."

	curl -sS --max-time 30 -X POST "$BASE/oauth2/token" -o "$WORK/token.json" \
		--data-urlencode grant_type=authorization_code --data-urlencode "code=$code" \
		--data-urlencode "redirect_uri=$redirect" --data-urlencode "client_id=$CLIENT_ID" \
		--data-urlencode "code_verifier=$verifier" --data-urlencode "resource=$BASE/mcp" ||
		die "Could not finish signing in to $HOST."
	local token
	token=$(js field "$WORK/token.json" access_token)
	[ -n "$token" ] || die "Sign-in failed: $(js field "$WORK/token.json" error_description)"
	(umask 077 && printf 'Authorization: Bearer %s' "$token" >"$WORK/auth.h")
	say "Signed in."
}

stop_listener() {
	if [ -n "${LISTENER:-}" ]; then
		pkill -P "$LISTENER" 2>/dev/null || true
		kill "$LISTENER" 2>/dev/null || true
		LISTENER=
	fi
}

release_client() {
	[ -n "${WORK:-}" ] && [ -f "$WORK/client.json" ] || return 0
	local id uri status
	id=$(js field "$WORK/client.json" client_id)
	uri=$(js field "$WORK/client.json" registration_client_uri)
	if [ -n "$id" ] && [ -f "$WORK/token.json" ]; then
		(umask 077 && printf '%s' "$(js field "$WORK/token.json" refresh_token)" >"$WORK/refresh")
		if [ -s "$WORK/refresh" ]; then
			curl -sS --max-time 15 -o /dev/null -X POST "$BASE/oauth2/revoke" --data-urlencode "token@$WORK/refresh" \
				--data-urlencode token_type_hint=refresh_token --data-urlencode "client_id=$id" 2>/dev/null || true
		fi
	fi
	status=
	if [ -n "$uri" ]; then
		(umask 077 && printf 'Authorization: Bearer %s' "$(js field "$WORK/client.json" registration_access_token)" >"$WORK/reg.h")
		status=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' -X DELETE -H @"$WORK/reg.h" "$uri" 2>/dev/null || true)
	fi
	rm -f "$WORK/client.json" "$WORK/reg.h" "$WORK/refresh" "$WORK/token.json" "$WORK/auth.h"
	if [ -n "$id" ]; then
		case $status in
			204 | 404) ;;
			*) say "Note: could not delete the temporary sign-in client $id from $HOST." ;;
		esac
	fi
}

cleanup() {
	stop_listener
	release_client
	[ -n "${WORK:-}" ] || return 0
	if [ -n "${DOMO_MCP_SETUP_DEBUG:-}" ]; then
		say "Debug: kept the discovery files in $WORK"
	else
		rm -rf "$WORK"
	fi
}

fetch_catalog() {
	local offset=0 count total
	mkdir -p "$WORK/catalog"
	while :; do
		curl -sS --max-time 60 -X POST "$BASE/api/ai/v1/toolkits/search" -H @"$WORK/auth.h" -H 'Content-Type: application/json' \
			-d "{\"offset\":$offset,\"limit\":50}" -o "$WORK/catalog/catalog-$(printf '%06d' "$offset").json" ||
			die "Could not read the AI Library on $HOST."
		count=$(js field "$WORK/catalog/catalog-$(printf '%06d' "$offset").json" toolkits.length)
		total=$(js field "$WORK/catalog/catalog-$(printf '%06d' "$offset").json" pageContext.totalCount)
		[ -n "$count" ] || die "Could not read the AI Library on $HOST. Your user needs the Use AI Services, Use AI Chat, and Use MCP grants."
		offset=$((offset + count))
		if [ "$count" -lt 50 ] || { [ -n "$total" ] && [ "$offset" -ge "$total" ]; }; then break; fi
	done
}

probe() {
	local id=$1 out=$2 url="$BASE/mcp/toolkits/$1" sid
	local hdr=(-H @"$WORK/auth.h" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
	curl -sS --max-time 60 -X POST "$url" "${hdr[@]}" -D "$out.headers" -o "$out.init" \
		-d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"domo-mcp-setup","version":"1"}}}' 2>/dev/null || return 0
	sid=$(grep -i '^mcp-session-id:' "$out.headers" | head -1 | cut -d' ' -f2 | tr -d '\r')
	[ -n "$sid" ] && hdr+=(-H "mcp-session-id: $sid")
	curl -sS --max-time 30 -X POST "$url" "${hdr[@]}" -o /dev/null -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' 2>/dev/null || true
	curl -sS --max-time 60 -X POST "$url" "${hdr[@]}" -o "$out.body" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' 2>/dev/null || true
}

discover() {
	local i=0 id rest
	say "Finding the MCP toolkits on $HOST..."
	fetch_catalog
	js candidates "$WORK/catalog" "$TOOLKITS_JSON" "$INCLUDE_CUSTOM" "$TOOLKITS" >"$WORK/candidates.tsv"
	mkdir -p "$WORK/probe"
	while IFS="	" read -r id rest; do
		probe "$id" "$WORK/probe/$id" &
		i=$((i + 1))
		[ $((i % PROBE_PARALLEL)) -eq 0 ] && wait
	done <"$WORK/candidates.tsv"
	wait
	js toolcounts "$WORK/probe" >"$WORK/counts.tsv"
	js servers "$WORK/candidates.tsv" "$WORK/counts.tsv" "$TOOLKITS_JSON" "$HOST" "$SUFFIX" "$TOOLKITS" >"$WORK/servers.out"
	awk -F '\t' '$1 == "note" { sub(/^note\t/, ""); print "Note: " $0 }' "$WORK/servers.out" >&2
	awk -F '\t' '$1 != "note"' "$WORK/servers.out" >"$WORK/servers.tsv"
	[ -s "$WORK/servers.tsv" ] && return
	[ -z "$TOOLKITS" ] || die "None of the toolkits given can be set up on $HOST."
	die "No MCP toolkits on $HOST answered. Your user needs the Use AI Services, Use AI Chat, and Use MCP grants; ask a Domo admin."
}

load_toolkit_data() {
	local src=${BASH_SOURCE[0]:-}
	if [ -n "$src" ] && [ -f "$src" ] && [ -f "$(dirname "$src")/toolkits.json" ]; then
		TOOLKITS_JSON="$(dirname "$src")/toolkits.json"
	elif curl -fsS --max-time 15 "$REPO_RAW/toolkits.json" -o "$WORK/toolkits.json" 2>/dev/null; then
		TOOLKITS_JSON="$WORK/toolkits.json"
	else
		die "Could not download the toolkit groups from $REPO_RAW/toolkits.json. Run again, or use --basic."
	fi
}

choose() {
	local n i name url label tools selected toolkits kind mark answer tok
	n=$(wc -l <"$WORK/servers.tsv" | tr -d ' ')
	SELECTED=()
	i=0
	while IFS="	" read -r name url label tools selected toolkits kind; do
		[ "$ALL" = 1 ] && SELECTED[i]=1 || SELECTED[i]=$selected
		i=$((i + 1))
	done <"$WORK/servers.tsv"
	if [ "$ALL" = 1 ] || [ -n "$TOOLKITS" ]; then return; fi

	while :; do
		{
			printf '\nMCP servers for %s:\n\n' "$HOST"
			i=0
			while IFS="	" read -r name url label tools selected toolkits kind; do
				[ "${SELECTED[i]}" = 1 ] && mark=x || mark=' '
				printf '  [%s] %2d  %-24s %4s tools  %s\n' "$mark" $((i + 1)) "$label" "$tools" "$name"
				printf '          %s\n' "$toolkits"
				i=$((i + 1))
			done <"$WORK/servers.tsv"
			printf '\n'
		} >/dev/tty
		ask "Type numbers to toggle (e.g. 2 5), a = all, n = none, Enter = continue: "
		answer=$(printf '%s' "$REPLY" | tr ',' ' ')
		[ -z "${answer// /}" ] && break
		for tok in $answer; do
			case $tok in
				a | A) i=0; while [ "$i" -lt "$n" ]; do SELECTED[i]=1; i=$((i + 1)); done ;;
				n | N) i=0; while [ "$i" -lt "$n" ]; do SELECTED[i]=0; i=$((i + 1)); done ;;
				*[!0-9]* | '') say "  Ignored \"$tok\"." ;;
				*)
					if [ "$tok" -ge 1 ] && [ "$tok" -le "$n" ]; then
						[ "${SELECTED[tok - 1]}" = 1 ] && SELECTED[tok - 1]=0 || SELECTED[tok - 1]=1
					else
						say "  No server $tok."
					fi
					;;
			esac
		done
	done
}

write_selected() {
	local i=0 line
	: >"$WORK/selected.tsv"
	while IFS= read -r line; do
		[ "${SELECTED[i]}" = 1 ] && printf '%s\n' "$line" >>"$WORK/selected.tsv"
		i=$((i + 1))
	done <"$WORK/servers.tsv"
	[ -s "$WORK/selected.tsv" ] || { say "No servers selected; nothing to do."; exit 0; }
}

report() {
	local client=$1 mode=${3:-} kind name detail extra
	say ""
	say "$(client_label "$client"): $2"
	if [ "$REMOVE" = 1 ] || [ "$mode" = remove ]; then
		if [ "$DRY_RUN" = 1 ]; then say "  Would remove:"; else say "  Removed:"; fi
	else
		if [ "$DRY_RUN" = 1 ]; then say "  Would add (= already there):"; else say "  Added (= already there):"; fi
	fi
	while IFS="	" read -r kind name detail extra; do
		case $kind in
			added) say "  + $name" ;;
			removed) say "  - $name" ;;
			present) say "  = $name (already there)" ;;
			conflict) say "  ! $name: skipped, that name already points at $detail" ;;
			duplicate) say "  ! $name: skipped, \"$detail\" already uses the same URL" ;;
			covered) say "  ! $name: skipped, \"$detail\" already has $extra" ;;
			replaced)
				say "  - $name: removed, \"$detail\" now has its toolkits"
				[ "$client" != claude-code ] || say "    To add it back: claude mcp add --transport http --scope user $name $extra"
				;;
			overlap) say "  ! $name: kept, but \"$detail\" has all of its toolkits, so those tools load twice" ;;
			partial) say "  ! $name: kept, but it shares toolkits with \"$detail\", so those tools load twice" ;;
			backup) say "  Backup: $name" ;;
			comments) say "  Note: comments in this file were not kept; the backup above has them." ;;
		esac
	done
}

configure_claude() {
	local file claude kind name url group rest added=0 failed=0
	file=$(client_file claude-code)
	claude=$(find_claude) || { say ""; say "Claude Code: skipped, the claude command was not found."; return; }
	js merge "$file" mcpServers type-url 0 "$STAMP" "$WORK/selected.tsv" >"$WORK/result-claude-code.tsv"
	report claude-code "$([ "$DRY_RUN" = 1 ] && printf 'would change user-scope servers' || printf 'user-scope servers')" <"$WORK/result-claude-code.tsv"
	[ "$DRY_RUN" = 1 ] && return
	: >"$WORK/claude-added.txt"
	while IFS="	" read -r kind name url; do
		[ "$kind" = added ] || continue
		if "$claude" mcp add --transport http --scope user "$name" "$url" >/dev/null 2>"$WORK/claude.err"; then
			printf '%s\n' "$name" >>"$WORK/claude-added.txt"
			added=$((added + 1))
		else
			say "  ! $name: claude mcp add failed: $(head -1 "$WORK/claude.err")"
			failed=1
		fi
	done <"$WORK/result-claude-code.tsv"
	while IFS="	" read -r kind name group rest; do
		if [ "$kind" = replaced ] && grep -qxF "$group" "$WORK/claude-added.txt"; then
			"$claude" mcp remove --scope user "$name" >/dev/null 2>&1 || say "  ! $name: claude mcp remove failed"
		fi
	done <"$WORK/result-claude-code.tsv"
	[ "$added" -gt 0 ] && have_tty || return 0
	ask "Sign in to the $added new Claude Code server(s) now? Each opens a browser tab. [Y/n] "
	case $REPLY in n* | N*) return ;; esac
	while IFS= read -r name; do
		say "  Signing in to $name..."
		claude_login "$claude" "$name" || { say "  ! $name: sign-in did not finish; run: claude mcp login $name"; failed=1; }
	done <"$WORK/claude-added.txt"
	if [ "$failed" = 0 ]; then CLAUDE_SIGNED_IN=1; fi
}

remove_claude() {
	local file claude kind name only_old=${1:-0}
	file=$(client_file claude-code)
	claude=$(find_claude) || { say ""; say "Claude Code: skipped, the claude command was not found."; return; }
	js remove "$file" mcpServers "$HOST" "$SUFFIX" 0 "$STAMP" "$only_old" >"$WORK/result-claude-code.tsv"
	report claude-code "user-scope servers" remove <"$WORK/result-claude-code.tsv"
	[ "$DRY_RUN" = 1 ] && return
	while IFS="	" read -r kind name; do
		[ "$kind" = removed ] && { "$claude" mcp remove --scope user "$name" >/dev/null 2>&1 || say "  ! $name: claude mcp remove failed"; }
	done <"$WORK/result-claude-code.tsv"
}

# Earlier versions added one server per Domo toolkit. Keeping those next to the grouped servers loads every tool twice.
offer_old_removal() {
	local c total=0
	: >"$WORK/old-clients"
	for c in $CLIENTS; do
		if [ "$c" = claude-code ]; then find_claude >/dev/null || continue; fi
		js remove "$(client_file "$c")" "$(client_key "$c")" "$HOST" "$SUFFIX" 0 "$STAMP" 1 >"$WORK/old-$c.tsv"
		[ -s "$WORK/old-$c.tsv" ] || continue
		printf '%s\n' "$c" >>"$WORK/old-clients"
		total=$((total + $(wc -l <"$WORK/old-$c.tsv")))
	done
	[ "$total" -gt 0 ] || return 0
	say ""
	say "Found $total server(s) from an earlier version of this setup, which added one server per toolkit:"
	while IFS= read -r c; do
		say "  $(client_label "$c"): $(cut -f2 "$WORK/old-$c.tsv" | paste -sd ' ' -)"
	done <"$WORK/old-clients"
	say "The new servers include the same toolkits, so keeping both would load those tools twice."
	if [ "$DRY_RUN" = 1 ]; then say "A real run would offer to remove them first."; return; fi
	have_tty || { say "Keeping them, since there is no terminal to ask on. To remove them, run again with --remove first."; return; }
	ask "Remove them first? [Y/n] "
	case $REPLY in n* | N*) return ;; esac
	while IFS= read -r c; do
		if [ "$c" = claude-code ]; then remove_claude 1; continue; fi
		js remove "$(client_file "$c")" "$(client_key "$c")" "$HOST" "$SUFFIX" 1 "$STAMP" 1 >"$WORK/result-$c.tsv"
		report "$c" "$(client_file "$c")" remove <"$WORK/result-$c.tsv"
	done <"$WORK/old-clients"
}

# After Domo Build Know-How (All Tools) is set up, the basic and grouped servers it covers load the same tools again.
offer_knowhow_removal() {
	local c name label claude kind n total=0
	name=$(awk -F '\t' '$7 == "knowhow" { print $1; exit }' "$WORK/selected.tsv")
	[ -n "$name" ] || return 0
	label=$(awk -F '\t' '$7 == "knowhow" { print $3; exit }' "$WORK/selected.tsv")
	: >"$WORK/kh-clients"
	for c in $CLIENTS; do
		[ -f "$WORK/result-$c.tsv" ] || continue
		awk -F '\t' -v n="$name" '($1 == "added" || $1 == "present" || $1 == "duplicate") && $2 == n { f = 1 } END { exit !f }' "$WORK/result-$c.tsv" || continue
		js knowhow "$(client_file "$c")" "$(client_key "$c")" "$HOST" "$SUFFIX" "$TOOLKITS_JSON" 0 "$STAMP" >"$WORK/kh-$c.tsv"
		[ -s "$WORK/kh-$c.tsv" ] || continue
		printf '%s\n' "$c" >>"$WORK/kh-clients"
		total=$((total + $(wc -l <"$WORK/kh-$c.tsv")))
	done
	[ "$total" -gt 0 ] || return 0
	say ""
	say "$label has the tools of the basic, automation, content, and data groups, so these servers load the same tools again:"
	while IFS= read -r c; do
		say "  $(client_label "$c"): $(cut -f2 "$WORK/kh-$c.tsv" | paste -sd ' ' -)"
	done <"$WORK/kh-clients"
	if [ "$DRY_RUN" = 1 ]; then say "A real run would offer to remove them."; return; fi
	have_tty || { say "Keeping them, since there is no terminal to ask on."; return; }
	ask "Remove them? [Y/n] "
	case $REPLY in n* | N*) return ;; esac
	while IFS= read -r c; do
		if [ "$c" = claude-code ]; then
			claude=$(find_claude) || continue
			report claude-code "user-scope servers" remove <"$WORK/kh-$c.tsv"
			while IFS="	" read -r kind n; do
				"$claude" mcp remove --scope user "$n" >/dev/null 2>&1 || say "  ! $n: claude mcp remove failed"
			done <"$WORK/kh-$c.tsv"
			continue
		fi
		js knowhow "$(client_file "$c")" "$(client_key "$c")" "$HOST" "$SUFFIX" "$TOOLKITS_JSON" 1 "$STAMP" >"$WORK/kh-result-$c.tsv"
		report "$c" "$(client_file "$c")" remove <"$WORK/kh-result-$c.tsv"
	done <"$WORK/kh-clients"
}

next_steps() {
	local c pending=''
	for c in $CLIENTS; do
		[ "$c" = claude-code ] && [ "$CLAUDE_SIGNED_IN" = 1 ] || pending="$pending $c"
	done
	[ -n "$pending" ] || return 0
	say ""
	say "Next: sign in to each server in your client(s). Each Domo server asks once."
	for c in $pending; do
		case $c in
			vscode) say "  VS Code: open Chat in the sidebar, enter /mcp, then click the Authenticate button." ;;
			copilot-cli)
				say "  GitHub Copilot CLI: in the terminal, enter copilot to start the CLI, then enter /mcp. On each domo-* server using the arrow keys or mouse to navigate, press enter or click, then arrow to and select Authenticate or press 5."
				say "  GitHub Copilot desktop app: open Customize > Installed in the desktop app, then click Sign In on each domo-* server."
				;;
			claude-code) say "  Claude Code: in the terminal, enter claude to start the CLI, then enter /mcp. On each domo-* server using the arrow keys or mouse to navigate, press enter or click, then Authenticate." ;;
			antigravity)
				say "  Antigravity CLI: in the terminal, enter agy to start the CLI, then enter /mcp. On each domo-* server using the arrow keys to navigate, press enter, then Authenticate." 
				say "  Antigravity desktop app or IDE: open Customizations > Installed > MCP Servers and click Authenticate on each domo-* server."
				;;
		esac
	done
}

main() {
	INSTANCE='' CLIENTS='' TOOLKITS='' ALL=0 BASIC=0 INCLUDE_CUSTOM=0 REMOVE=0 DRY_RUN=0 LISTENER='' CLAUDE_SIGNED_IN=0
	while [ $# -gt 0 ]; do
		case $1 in
			-c | --client) [ $# -ge 2 ] || die "$1 needs a client name."; add_clients "$2"; shift ;;
			--client=*) add_clients "${1#*=}" ;;
			-t | --toolkits) [ $# -ge 2 ] || die "$1 needs a list of toolkits."; TOOLKITS="$TOOLKITS,$2"; shift ;;
			--toolkits=*) TOOLKITS="$TOOLKITS,${1#*=}" ;;
			--all) ALL=1 ;;
			--basic) BASIC=1 ;;
			--include-custom) INCLUDE_CUSTOM=1 ;;
			--remove) REMOVE=1 ;;
			--dry-run) DRY_RUN=1 ;;
			-h | --help) usage; exit 0 ;;
			--version) printf '%s\n' "$VERSION"; exit 0 ;;
			-*) die "Unknown option $1 (see --help)." ;;
			*) [ -z "$INSTANCE" ] || die "Unexpected argument \"$1\"."; INSTANCE=$1 ;;
		esac
		shift
	done
	[ "$(uname -s)" = Darwin ] || die "This script is for macOS. On Windows, use setup.ps1."
	if [ -n "$TOOLKITS" ]; then
		TOOLKITS=$(printf '%s' "$TOOLKITS" | tr -s ', ' ',,' | sed 's/^,//; s/,$//')
		[ -n "$TOOLKITS" ] || die "--toolkits needs at least one group or toolkit ID."
		[ "$BASIC$ALL$REMOVE" = 000 ] || die "--toolkits can't be combined with --basic, --all, or --remove."
		[ "$INCLUDE_CUSTOM" = 0 ] || { say "Note: --include-custom is ignored with --toolkits; list custom toolkits by ID instead."; INCLUDE_CUSTOM=0; }
	fi

	local asked=0
	if [ -z "$INSTANCE" ]; then
		ask "Domo instance (for example acme.domo.com): "
		INSTANCE=$REPLY
		asked=1
	fi
	[ -n "$INSTANCE" ] || die "No instance given."
	HOST=$(normalize_host "$INSTANCE")
	if [ "$asked" = 1 ]; then
		if [ "$REMOVE" = 1 ]; then say "Removing MCP servers for https://$HOST"; else say "Setting up MCP for https://$HOST"; fi
	fi
	[ -n "$CLIENTS" ] || choose_clients
	CLIENTS=$(printf '%s' "$CLIENTS" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ' ')
	BASE="https://$HOST"
	SUFFIX=$(host_suffix "$HOST")
	STAMP=$(date +%Y%m%d-%H%M%S)
	WORK=$(mktemp -d "${TMPDIR:-/tmp}/domo-mcp-setup.XXXXXX")
	chmod 700 "$WORK"
	trap cleanup EXIT
	trap 'exit 130' INT TERM

	local c write=1
	[ "$DRY_RUN" = 1 ] && write=0 && say "Dry run: nothing will be written."

	if [ "$REMOVE" = 1 ]; then
		for c in $CLIENTS; do
			if [ "$c" = claude-code ]; then remove_claude; continue; fi
			js remove "$(client_file "$c")" "$(client_key "$c")" "$HOST" "$SUFFIX" "$write" "$STAMP" >"$WORK/result-$c.tsv"
			report "$c" "$(client_file "$c")" <"$WORK/result-$c.tsv"
		done
		say ""
		return
	fi

	if [ "$BASIC" = 1 ]; then
		printf 'domo-basic-%s\thttps://%s/mcp\tBasic\t-\t1\tDomo\n' "$SUFFIX" "$HOST" >"$WORK/selected.tsv"
	else
		check_instance
		load_toolkit_data
		sign_in
		discover
		release_client
		choose
		write_selected
		offer_old_removal
	fi
	for c in $CLIENTS; do
		if [ "$c" = claude-code ]; then configure_claude; continue; fi
		js merge "$(client_file "$c")" "$(client_key "$c")" "$(client_style "$c")" "$write" "$STAMP" "$WORK/selected.tsv" >"$WORK/result-$c.tsv"
		report "$c" "$(client_file "$c")" <"$WORK/result-$c.tsv"
	done
	offer_knowhow_removal
	[ "$DRY_RUN" = 1 ] || next_steps
	say ""
}

if [ -z "${DOMO_MCP_SETUP_LIB:-}" ]; then
	main "$@"
fi
