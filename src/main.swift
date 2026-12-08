import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SQLite3

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Modèle

struct Account: Identifiable, Hashable {
    let id: Int
    let raw: String
    let site: String
    let email: String
    let password: String
}

enum ToastKind { case success, info, warning }
struct ToastData: Equatable { let text: String; let icon: String; let kind: ToastKind }

// Format d'export.  full = site:email:mdp (ligne brute) · emailPass = email:mdp · emailOnly = email seul.
enum ExportMode {
    case full, emailPass, emailOnly
    var column: String {
        switch self {
        case .full:      return "raw"
        case .emailPass: return "email||':'||pw"
        case .emailOnly: return "email"
        }
    }
    // Clause supplémentaire : pour les emails seuls, on ignore les lignes sans adresse.
    var extraWhere: String { self == .emailOnly ? " AND email<>''" : "" }
    var suffix: String {
        switch self {
        case .full:      return ""
        case .emailPass: return "_email-pass"
        case .emailOnly: return "_emails"
        }
    }
}

// Parsing robuste : gère site:email:mdp ET les URL (https://, http://, android://…),
// le www., les ports (:443) et les chemins (/login). Le domaine = le vrai hôte.
func parseAccount(_ line: String) -> (site: String, email: String, pw: String) {
    var s = line.trimmingCharacters(in: .whitespaces)
    // retirer le protocole (scheme://) : ex. https://, http://, android://, ftp://
    if let r = s.range(of: "://") {
        let scheme = s[s.startIndex..<r.lowerBound]
        if !scheme.isEmpty && scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }) {
            s = String(s[r.upperBound...])
        }
    }
    let parts = s.components(separatedBy: ":")
    // repérer l'email (champ contenant « @ »)
    var emailIdx = -1
    for (i, p) in parts.enumerated() where p.contains("@") { emailIdx = i; break }

    var hostPart = "", email = "", pw = ""
    if emailIdx >= 1 {
        hostPart = parts[0..<emailIdx].joined(separator: ":")
        email = parts[emailIdx]
        pw = parts[(emailIdx + 1)...].joined(separator: ":")
    } else if emailIdx == 0 {
        email = parts[0]
        pw = parts.count > 1 ? parts[1...].joined(separator: ":") : ""
    } else {
        // pas d'email détecté : repli site:email:mdp
        hostPart = parts.count > 0 ? parts[0] : ""
        email = parts.count > 1 ? parts[1] : ""
        pw = parts.count > 2 ? parts[2...].joined(separator: ":") : ""
    }
    // domaine = hôte seul : couper au 1er « / » (chemin) puis au 1er « : » (port), enlever www.
    var host = hostPart
    if let i = host.firstIndex(of: "/") { host = String(host[host.startIndex..<i]) }
    if let i = host.firstIndex(of: ":") { host = String(host[host.startIndex..<i]) }
    host = host.lowercased()
    if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
    return (host, email, pw)
}

// MARK: - Fournisseurs de messagerie (regroupement des email:pass)

func emailDomain(_ email: String) -> String {
    guard let at = email.lastIndex(of: "@") else { return "" }
    return String(email[email.index(after: at)...]).lowercased()
        .trimmingCharacters(in: CharacterSet(charactersIn: "/ \t"))
}

// Fournisseur connu sans réseau (couvre l'immense majorité). nil = domaine personnalisé à résoudre par MX.
func knownProvider(_ dom: String) -> String? {
    let d = dom
    if d == "gmail.com" || d == "googlemail.com" { return "Google" }
    if d.hasPrefix("hotmail.") || d.hasPrefix("outlook.") || d.hasPrefix("live.") ||
       d == "msn.com" || d == "windowslive.com" || d == "passport.com" { return "Microsoft" }
    if d.hasPrefix("yahoo.") || d == "ymail.com" || d == "rocketmail.com" { return "Yahoo" }
    if d == "aol.com" || d == "aim.com" { return "AOL" }
    if d == "icloud.com" || d == "me.com" || d == "mac.com" { return "Apple" }
    if d == "proton.me" || d == "protonmail.com" || d == "pm.me" || d == "protonmail.ch" { return "Proton" }
    if d.hasPrefix("gmx.") || d == "mail.com" || d.hasPrefix("web.de") { return "GMX" }
    if d.hasPrefix("zoho.") { return "Zoho" }
    if d.hasPrefix("yandex.") || d == "ya.ru" { return "Yandex" }
    if d == "orange.fr" || d == "wanadoo.fr" { return "Orange" }
    if d == "free.fr" { return "Free" }
    if d == "sfr.fr" || d == "neuf.fr" { return "SFR" }
    if d == "laposte.net" { return "La Poste" }
    if d == "qq.com" || d == "163.com" || d == "126.com" || d == "foxmail.com" { return "Chine (QQ/163)" }
    return nil
}

// Déduit le fournisseur depuis l'hôte MX (ex. "aspmx.l.google.com" -> Google).
func providerFromMX(_ mxHost: String) -> String {
    let h = mxHost.lowercased()
    if h.contains("google") { return "Google" }
    if h.contains("outlook") || h.contains("microsoft") || h.contains("protection.outlook") { return "Microsoft" }
    if h.contains("yahoodns") || h.contains("yahoo") { return "Yahoo" }
    if h.contains("icloud") || h.contains("apple") { return "Apple" }
    if h.contains("proton") { return "Proton" }
    if h.contains("zoho") { return "Zoho" }
    if h.contains("yandex") { return "Yandex" }
    if h.contains("secureserver") { return "GoDaddy" }
    if h.contains("ovh") { return "OVH" }
    if h.contains("gandi") { return "Gandi" }
    if h.contains("one.com") || h.contains("mailprotect") { return "One.com" }
    if h.contains("gmx") || h.contains("web.de") { return "GMX" }
    return "Autres"
}

// Requête MX réelle via dig (réseau). Renvoie le fournisseur, ou "Autres" si rien.
func resolveMXProvider(_ dom: String) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/dig")
    p.arguments = ["+short", "+time=3", "+tries=1", "MX", dom]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
    do { try p.run() } catch { return "Autres" }
    p.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let out = String(data: data, encoding: .utf8) ?? ""
    // lignes : "10 aspmx.l.google.com." -> prendre le 1er hôte
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: " ")
        if let host = parts.last { return providerFromMX(String(host)) }
    }
    return "Autres"
}

// Catégorie de rangement d'une ligne : vrai site, sinon fournisseur email (offline), sinon vide (Sans site).
func categorize(_ line: String) -> (domain: String, email: String, pw: String, nosite: Bool, edom: String) {
    let p = parseAccount(line)
    if !p.site.isEmpty && p.site.contains(".") { return (p.site, p.email, p.pw, false, "") }
    if p.email.contains("@") {
        let ed = emailDomain(p.email)
        let prov = knownProvider(ed) ?? "Autres"
        return (prov, p.email, p.pw, true, ed)
    }
    return ("", p.email, p.pw, true, "")
}

// MARK: - Base SQLite (tient plusieurs Go sans saturer la mémoire)

final class DB {
    private var db: OpaquePointer?

    init(path: String) {
        sqlite3_open(path, &db)
        // --- Réglages moteur : indispensables pour rester fluide sur 100+ M de lignes ---
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("PRAGMA busy_timeout=8000;")          // attend un verrou au lieu d'échouer
        exec("PRAGMA temp_store=MEMORY;")          // tris/agrégats en RAM
        exec("PRAGMA cache_size=-262144;")         // 256 Mo de cache pages
        exec("PRAGMA mmap_size=1073741824;")       // 1 Go en lecture mappée mémoire
        exec("PRAGMA wal_autocheckpoint=20000;")   // ~80 Mo max de WAL avant fusion auto
        exec("""
            CREATE TABLE IF NOT EXISTS accounts(
              id INTEGER PRIMARY KEY,
              raw TEXT NOT NULL,
              domain TEXT,
              email TEXT,
              pw TEXT
            );
        """)
        exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_raw ON accounts(raw);")
        exec("CREATE INDEX IF NOT EXISTS idx_domain ON accounts(domain);")
        exec("ALTER TABLE accounts ADD COLUMN nosite INTEGER DEFAULT 0;") // ignoré si déjà présente
        exec("ALTER TABLE accounts ADD COLUMN edom TEXT DEFAULT '';")     // domaine de l'email (pour le MX)
        exec("CREATE INDEX IF NOT EXISTS idx_edom ON accounts(edom);")
        exec("CREATE TABLE IF NOT EXISTS mxcache(dom TEXT PRIMARY KEY, provider TEXT);")
        // --- Agrégats pré-calculés : la clé de la fluidité ---
        // domain_counts tient le nb de comptes par domaine (≈1,4 M lignes) : lu instantanément
        // au lieu de refaire un GROUP BY sur 123 M lignes à chaque affichage.
        exec("CREATE TABLE IF NOT EXISTS domain_counts(domain TEXT PRIMARY KEY, n INTEGER NOT NULL DEFAULT 0);")
        exec("CREATE INDEX IF NOT EXISTS idx_dc_n ON domain_counts(n);")
        // meta : compteurs globaux (total de comptes) lus sans scanner la table.
        exec("CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER);")
    }

    private func exec(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    // Consolide le WAL dans la base principale et le tronque à 0 (récupère l'espace disque).
    func checkpoint() { exec("PRAGMA wal_checkpoint(TRUNCATE);") }

    // MARK: Agrégats & compteurs

    func metaInt(_ k: String) -> Int? {
        var s: OpaquePointer?; var r: Int? = nil
        sqlite3_prepare_v2(db, "SELECT v FROM meta WHERE k=?;", -1, &s, nil)
        bindText(s, 1, k)
        if sqlite3_step(s) == SQLITE_ROW { r = Int(sqlite3_column_int64(s, 0)) }
        sqlite3_finalize(s); return r
    }
    func setMeta(_ k: String, _ v: Int) {
        var s: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta(k,v) VALUES(?,?);", -1, &s, nil)
        bindText(s, 1, k); sqlite3_bind_int64(s, 2, Int64(v)); sqlite3_step(s); sqlite3_finalize(s)
    }

    // Les agrégats sont-ils déjà construits ? (table remplie, ou base vide)
    func aggregatesReady() -> Bool {
        if scalar("SELECT COUNT(*) FROM domain_counts;") > 0 { return true }
        return scalar("SELECT EXISTS(SELECT 1 FROM accounts);") == 0
    }

    // Reconstruit entièrement domain_counts + meta.total en UN seul GROUP BY indexé
    // (streaming via idx_domain, mémoire basse). Sert de migration initiale et de filet
    // de sécurité après toute opération qui change les domaines en masse.
    func rebuildAggregates() {
        exec("BEGIN IMMEDIATE;")
        exec("DELETE FROM domain_counts;")
        exec("INSERT INTO domain_counts(domain, n) SELECT domain, COUNT(*) FROM accounts GROUP BY domain;")
        exec("COMMIT;")
        // total = somme des n (lecture de la petite table, pas de scan des 123 M lignes)
        setMeta("total", scalar("SELECT COALESCE(SUM(n),0) FROM domain_counts;"))
        exec("ANALYZE;")      // aide le planificateur sur les requêtes suivantes
        checkpoint()
    }

    // Applique en incrémental des ajouts (domaine -> nb de nouvelles lignes) à l'agrégat.
    // Exact : appelé avec le nombre réel de lignes insérées (doublons exclus).
    func applyDomainAdds(_ adds: [String: Int], total: Int) {
        if adds.isEmpty { if total != 0 { setMeta("total", (metaInt("total") ?? 0) + total) }; return }
        exec("BEGIN IMMEDIATE;")
        var s: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO domain_counts(domain,n) VALUES(?,?) ON CONFLICT(domain) DO UPDATE SET n=n+excluded.n;", -1, &s, nil)
        for (d, k) in adds {
            sqlite3_reset(s); sqlite3_clear_bindings(s)
            bindText(s, 1, d); sqlite3_bind_int64(s, 2, Int64(k)); sqlite3_step(s)
        }
        sqlite3_finalize(s)
        exec("COMMIT;")
        setMeta("total", (metaInt("total") ?? 0) + total)
    }

    private func bindText(_ stmt: OpaquePointer?, _ i: Int32, _ s: String) {
        sqlite3_bind_text(stmt, i, s, -1, SQLITE_TRANSIENT)
    }

    // Import en flux : lecture par blocs de 1 Mo, insertion par transaction.
    func importFile(_ path: String,
                    progress: @escaping (Double) -> Void,
                    completion: @escaping (_ added: Int, _ dup: Int) -> Void) {
        guard let fh = FileHandle(forReadingAtPath: path) else { completion(0, 0); return }
        let total = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0

        var processed = 0, addedCount = 0
        var adds: [String: Int] = [:]
        exec("BEGIN TRANSACTION;")
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO accounts(raw,domain,email,pw,nosite,edom) VALUES(?,?,?,?,?,?);", -1, &stmt, nil)

        func insert(_ line: String) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return }
            processed += 1
            let c = categorize(t)
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            bindText(stmt, 1, t)
            bindText(stmt, 2, c.domain)
            bindText(stmt, 3, c.email)
            bindText(stmt, 4, c.pw)
            sqlite3_bind_int(stmt, 5, c.nosite ? 1 : 0)
            bindText(stmt, 6, c.edom)
            sqlite3_step(stmt)
            if sqlite3_changes(db) == 1 { adds[c.domain, default: 0] += 1; addedCount += 1 } // vraie insertion (pas un doublon)
        }

        var leftover = Data()
        var read = 0
        let newline: UInt8 = 0x0A
        while true {
            autoreleasepool {
                let chunk = (try? fh.read(upToCount: 1 << 20)) ?? nil
                guard let chunk = chunk, !chunk.isEmpty else { read = -1; return }
                read += chunk.count
                var buf = leftover; buf.append(chunk)
                var start = buf.startIndex
                while let nl = buf[start...].firstIndex(of: newline) {
                    let lineData = buf[start..<nl]
                    if let s = String(data: lineData, encoding: .utf8) { insert(s) }
                    start = buf.index(after: nl)
                }
                leftover = Data(buf[start...])
                if total > 0 { DispatchQueue.main.async { progress(min(1.0, Double(read) / Double(total))) } }
            }
            if read == -1 { break }
        }
        if let s = String(data: leftover, encoding: .utf8) { insert(s) }

        sqlite3_finalize(stmt)
        exec("COMMIT;")
        try? fh.close()

        applyDomainAdds(adds, total: addedCount)   // met à jour l'agrégat en incrémental
        checkpoint()                               // évite un WAL géant après un gros import
        completion(addedCount, processed - addedCount)
    }

    @discardableResult
    func addLines(_ lines: [String]) -> (added: Int, dup: Int) {
        var processed = 0, addedCount = 0
        var adds: [String: Int] = [:]
        exec("BEGIN TRANSACTION;")
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO accounts(raw,domain,email,pw,nosite,edom) VALUES(?,?,?,?,?,?);", -1, &stmt, nil)
        for raw in lines {
            let t = raw.trimmingCharacters(in: .whitespaces); if t.isEmpty { continue }
            processed += 1
            let c = categorize(t)
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            bindText(stmt, 1, t); bindText(stmt, 2, c.domain); bindText(stmt, 3, c.email); bindText(stmt, 4, c.pw)
            sqlite3_bind_int(stmt, 5, c.nosite ? 1 : 0); bindText(stmt, 6, c.edom)
            sqlite3_step(stmt)
            if sqlite3_changes(db) == 1 { adds[c.domain, default: 0] += 1; addedCount += 1 }
        }
        sqlite3_finalize(stmt); exec("COMMIT;")
        applyDomainAdds(adds, total: addedCount)
        return (addedCount, processed - addedCount)
    }

    // Ajoute des adresses email seules, sans mot de passe (raw = email, pw vide).
    // Chaque ligne = une adresse ; si la ligne contient d'autres champs, on garde le jeton avec « @ ».
    func addEmails(_ lines: [String]) -> (added: Int, dup: Int) {
        var processed = 0, addedCount = 0
        var adds: [String: Int] = [:]
        exec("BEGIN TRANSACTION;")
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO accounts(raw,domain,email,pw,nosite,edom) VALUES(?,?,?,?,?,?);", -1, &stmt, nil)
        for line in lines {
            var e = line.trimmingCharacters(in: .whitespaces)
            if e.isEmpty { continue }
            // isoler l'adresse si d'autres champs sont collés (espaces, virgules, points-virgules, deux-points, tab)
            if !e.contains("@") || e.contains(where: { " ,;\t".contains($0) }) {
                for tok in e.components(separatedBy: CharacterSet(charactersIn: " ,;:\t")) where tok.contains("@") { e = tok; break }
            }
            guard e.contains("@") else { continue }
            processed += 1
            let ed = emailDomain(e)
            let dom = knownProvider(ed) ?? "Autres"
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            bindText(stmt, 1, e); bindText(stmt, 2, dom); bindText(stmt, 3, e); bindText(stmt, 4, "")
            sqlite3_bind_int(stmt, 5, 1); bindText(stmt, 6, ed)
            sqlite3_step(stmt)
            if sqlite3_changes(db) == 1 { adds[dom, default: 0] += 1; addedCount += 1 }
        }
        sqlite3_finalize(stmt); exec("COMMIT;")
        applyDomainAdds(adds, total: addedCount)
        return (addedCount, processed - addedCount)
    }

    // Total lu depuis meta (instantané) ; repli sur un COUNT(*) si l'agrégat n'est pas encore construit.
    func count() -> Int { metaInt("total") ?? scalar("SELECT COUNT(*) FROM accounts;") }
    // Nb de domaines = nb de lignes de l'agrégat (≈1,4 M, instantané) au lieu d'un COUNT(DISTINCT) sur 123 M.
    func domainCount() -> Int { scalar("SELECT COUNT(*) FROM domain_counts WHERE domain<>'';") }
    func countForDomain(_ d: String) -> Int {
        var stmt: OpaquePointer?; var n = 0
        sqlite3_prepare_v2(db, "SELECT n FROM domain_counts WHERE domain=?;", -1, &stmt, nil)
        bindText(stmt, 1, d)
        if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
        sqlite3_finalize(stmt); return n
    }

    private func scalar(_ sql: String) -> Int {
        var stmt: OpaquePointer?; var n = 0
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
        sqlite3_finalize(stmt); return n
    }

    func topDomains(_ limit: Int) -> [(String, Int)] {
        // Lecture directe de l'agrégat, trié par n (index idx_dc_n). Instantané.
        rows("SELECT domain, n FROM domain_counts WHERE domain<>'' ORDER BY n DESC LIMIT \(limit);")
    }
    func searchDomains(_ q: String, _ limit: Int) -> [(String, Int)] {
        // Recherche sur ≈1,4 M domaines (agrégat) au lieu d'un LIKE sur 123 M lignes.
        var stmt: OpaquePointer?; var out: [(String, Int)] = []
        sqlite3_prepare_v2(db, "SELECT domain, n FROM domain_counts WHERE domain<>'' AND domain LIKE ? ORDER BY n DESC LIMIT ?;", -1, &stmt, nil)
        bindText(stmt, 1, "%\(q.lowercased())%"); sqlite3_bind_int(stmt, 2, Int32(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            let d = String(cString: sqlite3_column_text(stmt, 0)); let c = Int(sqlite3_column_int64(stmt, 1))
            out.append((d, c))
        }
        sqlite3_finalize(stmt); return out
    }
    private func rows(_ sql: String) -> [(String, Int)] {
        var stmt: OpaquePointer?; var out: [(String, Int)] = []
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c0 = sqlite3_column_text(stmt, 0) else { continue }
            out.append((String(cString: c0), Int(sqlite3_column_int64(stmt, 1))))
        }
        sqlite3_finalize(stmt); return out
    }

    func accounts(domain: String, limit: Int) -> [Account] {
        var stmt: OpaquePointer?; var out: [Account] = []
        sqlite3_prepare_v2(db, "SELECT id,raw,domain,email,pw FROM accounts WHERE domain=? LIMIT ?;", -1, &stmt, nil)
        bindText(stmt, 1, domain); sqlite3_bind_int(stmt, 2, Int32(limit))
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(readRow(stmt)) }
        sqlite3_finalize(stmt); return out
    }

    private func readRow(_ stmt: OpaquePointer?) -> Account {
        func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        return Account(id: Int(sqlite3_column_int64(stmt, 0)), raw: col(1), site: col(2), email: col(3), password: col(4))
    }

    // Export d'un domaine en flux, selon le format choisi (brut / email:mdp / email seul).
    func exportDomain(_ domain: String, to url: URL, mode: ExportMode) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { return }
        let sql = "SELECT \(mode.column) FROM accounts WHERE domain=?\(mode.extraWhere);"
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        bindText(stmt, 1, domain)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { fh.write((String(cString: c) + "\n").data(using: .utf8)!) }
        }
        sqlite3_finalize(stmt); try? fh.close()
    }

    // Export de toute la base en flux, selon le format choisi.
    func exportAll(to url: URL, mode: ExportMode) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { return }
        // emailOnly : on part d'un WHERE au lieu d'un AND (pas de clause existante).
        let whereClause = mode == .emailOnly ? " WHERE email<>''" : ""
        let sql = "SELECT \(mode.column) FROM accounts\(whereClause);"
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { fh.write((String(cString: c) + "\n").data(using: .utf8)!) }
        }
        sqlite3_finalize(stmt); try? fh.close()
    }

    func rawLines(domain: String, limit: Int) -> [String] {
        var stmt: OpaquePointer?; var out: [String] = []
        sqlite3_prepare_v2(db, "SELECT raw FROM accounts WHERE domain=? LIMIT ?;", -1, &stmt, nil)
        bindText(stmt, 1, domain); sqlite3_bind_int(stmt, 2, Int32(limit))
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(String(cString: sqlite3_column_text(stmt, 0))) }
        sqlite3_finalize(stmt); return out
    }

    func wipe() {
        exec("DELETE FROM accounts;")
        exec("DELETE FROM domain_counts;")
        setMeta("total", 0)
        checkpoint()
    }

    // Réindexe domain/email/pw de toutes les lignes avec le parsing actuel (corrige les anciennes données).
    // Traitement par lots : mémoire basse même sur plusieurs millions de lignes.
    func reparseAll(progress: @escaping (Double) -> Void) {
        let total = max(count(), 1)
        var maxId = 0
        var m: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(id),0) FROM accounts;", -1, &m, nil)
        if sqlite3_step(m) == SQLITE_ROW { maxId = Int(sqlite3_column_int64(m, 0)) }
        sqlite3_finalize(m)

        var u: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE accounts SET domain=?,email=?,pw=?,nosite=?,edom=? WHERE id=?;", -1, &u, nil)

        let batch = 50_000
        var lo = 0, done = 0
        while lo <= maxId {
            let hi = lo + batch - 1
            var ids: [Int] = [], raws: [String] = []
            ids.reserveCapacity(batch); raws.reserveCapacity(batch)
            var s: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT id, raw FROM accounts WHERE id BETWEEN ? AND ?;", -1, &s, nil)
            sqlite3_bind_int64(s, 1, Int64(lo)); sqlite3_bind_int64(s, 2, Int64(hi))
            while sqlite3_step(s) == SQLITE_ROW {
                ids.append(Int(sqlite3_column_int64(s, 0)))
                raws.append(String(cString: sqlite3_column_text(s, 1)))
            }
            sqlite3_finalize(s)

            exec("BEGIN TRANSACTION;")
            for k in 0..<ids.count {
                let c = categorize(raws[k])
                sqlite3_reset(u); sqlite3_clear_bindings(u)
                bindText(u, 1, c.domain); bindText(u, 2, c.email); bindText(u, 3, c.pw)
                sqlite3_bind_int(u, 4, c.nosite ? 1 : 0); bindText(u, 5, c.edom); sqlite3_bind_int64(u, 6, Int64(ids[k]))
                sqlite3_step(u)
            }
            exec("COMMIT;")
            done += ids.count
            let pr = Double(done) / Double(total)
            DispatchQueue.main.async { progress(pr) }
            lo = hi + 1
        }
        sqlite3_finalize(u)
    }

    // Domaines email « Autres » (perso) encore à résoudre par MX. Renvoie les domaines distincts.
    func unresolvedEmailDomains(limit: Int) -> [String] {
        var out: [String] = []; var s: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT DISTINCT edom FROM accounts WHERE nosite=1 AND domain='Autres' AND edom<>'' AND edom NOT IN (SELECT dom FROM mxcache) LIMIT ?;", -1, &s, nil)
        sqlite3_bind_int(s, 1, Int32(limit))
        while sqlite3_step(s) == SQLITE_ROW { if let c = sqlite3_column_text(s, 0) { out.append(String(cString: c)) } }
        sqlite3_finalize(s); return out
    }

    func cachedProvider(_ dom: String) -> String? {
        var s: OpaquePointer?; var r: String? = nil
        sqlite3_prepare_v2(db, "SELECT provider FROM mxcache WHERE dom=?;", -1, &s, nil)
        bindText(s, 1, dom)
        if sqlite3_step(s) == SQLITE_ROW, let c = sqlite3_column_text(s, 0) { r = String(cString: c) }
        sqlite3_finalize(s); return r
    }

    func setCachedProvider(_ dom: String, _ provider: String) {
        var s: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO mxcache(dom,provider) VALUES(?,?);", -1, &s, nil)
        bindText(s, 1, dom); bindText(s, 2, provider); sqlite3_step(s); sqlite3_finalize(s)
    }

    // Applique un fournisseur à toutes les lignes sans site d'un domaine email donné (via l'index edom).
    func applyProvider(emailDomain dom: String, provider: String) {
        var s: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE accounts SET domain=? WHERE nosite=1 AND edom=?;", -1, &s, nil)
        bindText(s, 1, provider); bindText(s, 2, dom); sqlite3_step(s); sqlite3_finalize(s)
    }
}

// MARK: - Store

let DISPLAY_CAP = 2000   // nb max de lignes affichées à la fois

final class Store: ObservableObject {
    let db: DB
    @Published var query = ""
    @Published var selectedDomain: String? = nil
    @Published var sidebarDomains: [(name: String, count: Int)] = []
    @Published var detailAccounts: [Account] = []
    @Published var detailTotal = 0
    @Published var totalCount = 0
    @Published var totalDomains = 0
    @Published var emptyCount = 0
    @Published var topDomainsCache: [(name: String, count: Int)] = []
    @Published var revealed: Set<Int> = []
    @Published var status = ""
    @Published var toast: ToastData? = nil
    // import / réindexation
    @Published var importing = false
    @Published var importProgress = 0.0
    @Published var migrating = false
    @Published var migrateProgress = 0.0
    @Published var preparing = false      // construction initiale des agrégats (une seule fois)
    // sheets
    @Published var showAdd = false
    @Published var addEmailsOnly = false
    @Published var pasteText = ""
    private var toastToken = UUID()
    private var sidebarWork: DispatchWorkItem?      // anti-rebond de la recherche
    private let work = DispatchQueue(label: "trielv.db", qos: .userInitiated)

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TRIELV", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = DB(path: dir.appendingPathComponent("trielv.db").path)
        bootstrap()
    }

    // Démarrage : consolide le WAL, construit les agrégats au besoin (une seule fois),
    // puis affiche des stats instantanées. Tout se fait hors du thread UI.
    private func bootstrap() {
        work.async {
            self.db.checkpoint()   // consolide un éventuel WAL géant hérité (ex. 20 Go)

            // Construction initiale des agrégats (nouvelle version, ou base jamais indexée).
            let needAgg = UserDefaults.standard.integer(forKey: "aggVersion") < 1 || !self.db.aggregatesReady()
            if needAgg {
                DispatchQueue.main.async { self.preparing = true }
                self.db.rebuildAggregates()
                UserDefaults.standard.set(1, forKey: "aggVersion")
                DispatchQueue.main.async { self.preparing = false }
            }
            // Afficher les stats TOUT DE SUITE (on est déjà sur la file `work`), avant la tâche MX de fond.
            self.pushStatsInline()
            let side0 = self.db.topDomains(300)
            DispatchQueue.main.async { self.sidebarDomains = side0.map { ($0.0, $0.1) } }

            // Ancienne migration de parsing (URL/http) : ne tourne que sur une base jamais corrigée.
            if UserDefaults.standard.integer(forKey: "parserVersion") < 3 {
                if self.db.count() > 0 {
                    DispatchQueue.main.async { self.migrating = true; self.migrateProgress = 0 }
                    self.db.reparseAll { pr in self.migrateProgress = pr }
                    self.db.rebuildAggregates()   // les domaines ont changé : agrégat refait
                    DispatchQueue.main.async {
                        self.migrating = false
                        self.notify("Réindexation terminée : domaines corrigés.", "checkmark.seal.fill")
                        self.refreshStats(); self.refreshSidebar()
                        if let d = self.selectedDomain { self.selectDomain(d) }
                    }
                }
                UserDefaults.standard.set(3, forKey: "parserVersion")
            }

            self.resolveProviders()   // classement MX des domaines perso, en arrière-plan
        }
    }

    // Résout les fournisseurs des domaines email personnalisés via MX (réseau), en arrière-plan, avec cache.
    @Published var resolvingMX = false
    func resolveProviders() {
        work.async {
            if self.db.unresolvedEmailDomains(limit: 1).isEmpty { return }
            DispatchQueue.main.async { self.resolvingMX = true }
            self.resolveRound(0)
        }
    }

    // Un lot par cycle. Point clé : la résolution réseau (lente) se fait HORS de la file `work`,
    // et on ré-enfile le lot suivant via `work.async`. La file est donc libre entre les lots →
    // l'affichage des stats, la recherche et l'ouverture d'un domaine ne sont jamais gelés.
    private func resolveRound(_ rounds: Int) {
        work.async {
            let doms = self.db.unresolvedEmailDomains(limit: 400)
            if doms.isEmpty || rounds > 500 {   // terminé (ou garde-fou)
                self.db.rebuildAggregates()
                self.pushStatsInline()
                let side = self.db.topDomains(300)
                DispatchQueue.main.async {
                    self.resolvingMX = false
                    self.notify("Classement par fournisseur (MX) terminé.", "tray.2.fill")
                    self.sidebarDomains = side.map { ($0.0, $0.1) }
                }
                return
            }
            // lecture rapide du cache sur `work` ; le reste part en réseau
            var cached = [String: String](); var toResolve: [String] = []
            for d in doms { if let p = self.db.cachedProvider(d) { cached[d] = p } else { toResolve.append(d) } }

            let net = DispatchQueue(label: "trielv.mx.net", attributes: .concurrent)
            net.async {
                var results = cached
                let lock = NSLock(); let grp = DispatchGroup(); let sem = DispatchSemaphore(value: 16)
                for d in toResolve {
                    grp.enter(); sem.wait()
                    net.async { let p = resolveMXProvider(d); lock.lock(); results[d] = p; lock.unlock(); sem.signal(); grp.leave() }
                }
                grp.wait()
                // retour sur `work` juste pour les écritures (rapides), puis lot suivant
                self.work.async {
                    for (d, p) in results { self.db.setCachedProvider(d, p); if p != "Autres" { self.db.applyProvider(emailDomain: d, provider: p) } }
                    self.resolveRound(rounds + 1)
                }
            }
        }
    }

    func notify(_ text: String, _ icon: String = "checkmark.circle.fill", _ kind: ToastKind = .success) {
        status = text
        let id = UUID(); toastToken = id
        withAnimation(.spring(response: 0.3)) { toast = ToastData(text: text, icon: icon, kind: kind) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if self.toastToken == id { withAnimation { self.toast = nil } }
        }
    }

    // Calcule les stats et les pousse à l'UI. À appeler UNIQUEMENT depuis la file `work`
    // (évite d'enfiler un bloc qui pourrait être retardé derrière une tâche de fond).
    private func pushStatsInline() {
        let c = db.count(); let d = db.domainCount(); let top = db.topDomains(12); let e = db.countForDomain("")
        DispatchQueue.main.async {
            self.totalCount = c; self.totalDomains = d; self.emptyCount = e
            self.topDomainsCache = top.map { ($0.0, $0.1) }
        }
    }

    func refreshStats() {
        work.async {
            let c = self.db.count(); let d = self.db.domainCount(); let top = self.db.topDomains(12)
            let e = self.db.countForDomain("")
            DispatchQueue.main.async {
                self.totalCount = c; self.totalDomains = d; self.emptyCount = e
                self.topDomainsCache = top.map { ($0.0, $0.1) }
            }
        }
    }

    func refreshSidebar() {
        let q = query.trimmingCharacters(in: .whitespaces)
        sidebarWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let res = q.isEmpty ? self.db.topDomains(300) : self.db.searchDomains(q, 300)
            DispatchQueue.main.async { self.sidebarDomains = res.map { ($0.0, $0.1) } }
        }
        sidebarWork = item
        work.asyncAfter(deadline: .now() + 0.12, execute: item)   // regroupe les frappes rapides
    }

    func selectDomain(_ d: String?) {
        selectedDomain = d
        revealed.removeAll()
        guard let d = d else { detailAccounts = []; detailTotal = 0; return }
        work.async {
            let accs = self.db.accounts(domain: d, limit: DISPLAY_CAP)
            let total = self.db.countForDomain(d)
            DispatchQueue.main.async { self.detailAccounts = accs; self.detailTotal = total }
        }
    }

    func importFiles(_ paths: [String]) {
        importing = true; importProgress = 0
        work.async {
            var totalAdded = 0, totalDup = 0
            for p in paths {
                let sem = DispatchSemaphore(value: 0)
                self.db.importFile(p, progress: { pr in self.importProgress = pr }) { a, d in
                    totalAdded += a; totalDup += d; sem.signal()
                }
                sem.wait()
            }
            DispatchQueue.main.async {
                self.importing = false
                var msg = "\(totalAdded) ajouté\(totalAdded > 1 ? "s" : "") depuis \(paths.count) fichier\(paths.count > 1 ? "s" : "")"
                if totalDup > 0 { msg += " · \(totalDup) doublon\(totalDup > 1 ? "s" : "") ignoré\(totalDup > 1 ? "s" : "")" }
                self.notify(msg, "square.and.arrow.down.fill")
                self.refreshStats(); self.refreshSidebar()
                if let d = self.selectedDomain { self.selectDomain(d) }
            }
        }
    }

    func addPasted(_ t: String) {
        let lines = t.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        work.async {
            let r = self.db.addLines(lines)
            DispatchQueue.main.async {
                var msg = "\(r.added) ajouté\(r.added > 1 ? "s" : "")"
                if r.dup > 0 { msg += " · \(r.dup) doublon\(r.dup > 1 ? "s" : "") ignoré\(r.dup > 1 ? "s" : "")" }
                self.notify(msg, "plus.circle.fill")
                self.refreshStats(); self.refreshSidebar()
            }
        }
    }

    // Ajout d'adresses email seules (sans mot de passe).
    func addPastedEmails(_ t: String) {
        let lines = t.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        work.async {
            let r = self.db.addEmails(lines)
            DispatchQueue.main.async {
                var msg = "\(r.added) email\(r.added > 1 ? "s" : "") ajouté\(r.added > 1 ? "s" : "")"
                if r.dup > 0 { msg += " · \(r.dup) doublon\(r.dup > 1 ? "s" : "") ignoré\(r.dup > 1 ? "s" : "")" }
                self.notify(msg, "envelope.fill")
                self.refreshStats(); self.refreshSidebar()
            }
        }
    }

    func displayName(_ d: String?) -> String {
        guard let d = d else { return "" }
        return d.isEmpty ? "Sans site" : d
    }

    func exportSelected(mode: ExportMode) {
        guard let d = selectedDomain else { return }
        let base = (d.isEmpty ? "sans_site" : d.replacingOccurrences(of: ".", with: "_"))
        let name = base + mode.suffix + ".txt"
        let p = NSSavePanel(); p.nameFieldStringValue = name; p.allowedContentTypes = [.plainText]
        if p.runModal() == .OK, let url = p.url {
            work.async {
                self.db.exportDomain(d, to: url, mode: mode)
                DispatchQueue.main.async { self.notify("Export terminé : \(url.lastPathComponent)", "square.and.arrow.up.fill") }
            }
        }
    }

    func exportAll(mode: ExportMode) {
        guard totalCount > 0 else { notify("Base vide.", "exclamationmark.triangle.fill", .warning); return }
        let name = "trielv_export" + (mode == .full ? "_complet" : mode.suffix) + ".txt"
        let p = NSSavePanel(); p.nameFieldStringValue = name; p.allowedContentTypes = [.plainText]
        if p.runModal() == .OK, let url = p.url {
            notify("Export en cours…", "square.and.arrow.up.fill", .info)
            work.async {
                self.db.exportAll(to: url, mode: mode)
                DispatchQueue.main.async { self.notify("Export complet terminé : \(url.lastPathComponent)", "checkmark.circle.fill") }
            }
        }
    }

    func copyDomain() {
        guard let d = selectedDomain else { return }
        work.async {
            let lines = self.db.rawLines(domain: d, limit: 100_000)
            DispatchQueue.main.async {
                self.copy(lines.joined(separator: "\n"), "\(lines.count) ligne(s) copiée(s).")
            }
        }
    }

    func copy(_ s: String, _ msg: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
        notify(msg, "doc.on.doc.fill", .info)
    }

    func isRevealed(_ a: Account) -> Bool { revealed.contains(a.id) }
    func toggleReveal(_ a: Account) { if revealed.contains(a.id) { revealed.remove(a.id) } else { revealed.insert(a.id) } }
}

// MARK: - Dialogues fichier

enum FileDialogs {
    static func openTxt() -> [String] {
        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = false
        p.allowedContentTypes = [.plainText, UTType(filenameExtension: "txt") ?? .plainText, .commaSeparatedText]
        return p.runModal() == .OK ? p.urls.map { $0.path } : []
    }
}

// MARK: - Vue principale

struct RootView: View {
    @StateObject var store = Store()

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store).navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            DetailView(store: store)
        }
        .frame(minWidth: 840, minHeight: 580)
        .toolbar { toolbar }
        .sheet(isPresented: $store.showAdd) { addSheet }
        .overlay(alignment: .top) { toastView }
        .overlay { if store.importing { importOverlay } }
        .overlay { if store.migrating { migrateOverlay } }
        .overlay { if store.preparing { prepareOverlay } }
        .onAppear { Updater.check(silent: true) { s in if !s.isEmpty { store.status = s } } }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { let f = FileDialogs.openTxt(); if !f.isEmpty { store.importFiles(f) } }
                label: { Label("Importer", systemImage: "square.and.arrow.down") }
            Button { store.pasteText = ""; store.showAdd = true }
                label: { Label("Ajouter", systemImage: "plus") }
            Menu {
                Button("Avec domaine  (site:email:pass)") { store.exportAll(mode: .full) }
                Button("Sans domaine  (email:pass)") { store.exportAll(mode: .emailPass) }
                Button("Emails seulement  (sans mot de passe)") { store.exportAll(mode: .emailOnly) }
            } label: { Label("Exporter tout", systemImage: "square.and.arrow.up.on.square") }
                .disabled(store.totalCount == 0)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.status = "Vérification…"; Updater.check(silent: false) { s in store.status = s } }
                label: { Label("Mises à jour", systemImage: "arrow.triangle.2.circlepath") }
        }
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ajouter des comptes").font(.headline)
            Picker("", selection: $store.addEmailsOnly) {
                Text("Comptes (site:email:mdp)").tag(false)
                Text("Emails seuls (sans mot de passe)").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            Text(store.addEmailsOnly
                 ? "Une adresse email par ligne.  Elles sont rangées par fournisseur (Google, Microsoft…)."
                 : "Une ligne par compte :  site:email:motdepasse")
                .font(.caption).foregroundColor(.secondary)
            TextEditor(text: $store.pasteText).font(.system(.body, design: .monospaced))
                .frame(minWidth: 520, minHeight: 240)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
            HStack {
                Button("Annuler") { store.showAdd = false }
                Spacer()
                Button("Ajouter") {
                    if store.addEmailsOnly { store.addPastedEmails(store.pasteText) }
                    else { store.addPasted(store.pasteText) }
                    store.showAdd = false
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18)
    }

    @ViewBuilder private var toastView: some View {
        if let t = store.toast {
            let color: Color = t.kind == .warning ? .orange : (t.kind == .info ? .blue : .green)
            HStack(spacing: 10) {
                Image(systemName: t.icon).font(.system(size: 16, weight: .semibold))
                Text(t.text).font(.system(size: 13, weight: .medium)).lineLimit(2)
            }
            .foregroundColor(.white).padding(.horizontal, 16).padding(.vertical, 11)
            .background(Capsule().fill(color)).shadow(color: .black.opacity(0.18), radius: 10, y: 3)
            .padding(.top, 12).transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var importOverlay: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: store.importProgress) { Text("Import en cours…").font(.headline) }
                    .frame(width: 280)
                Text("\(Int(store.importProgress * 100)) %").font(.system(.body, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            .padding(28).background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .windowBackgroundColor)))
            .shadow(radius: 20)
        }
    }

    private var prepareOverlay: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text("Préparation de la base…").font(.headline)
                Text("Indexation unique pour un affichage instantané.\nCela n'arrive qu'une fois.")
                    .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
            .padding(28).background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .windowBackgroundColor)))
            .shadow(radius: 20)
        }
    }

    private var migrateOverlay: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: store.migrateProgress) { Text("Réindexation des domaines…").font(.headline) }
                    .frame(width: 300)
                Text("\(Int(store.migrateProgress * 100)) %").font(.system(.body, design: .monospaced))
                    .foregroundColor(.secondary)
                Text("Correction unique des anciennes données (URL, http/https).")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(28).background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .windowBackgroundColor)))
            .shadow(radius: 20)
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Rechercher un site…", text: $store.query)
                    .textFieldStyle(.plain)
                    .onChange(of: store.query) { _ in store.refreshSidebar() }
                if !store.query.isEmpty {
                    Button { store.query = ""; store.refreshSidebar() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            .padding(10)

            List(selection: Binding(get: { store.selectedDomain }, set: { store.selectDomain($0) })) {
                if store.emptyCount > 0 && store.query.isEmpty {
                    Section {
                        HStack {
                            Image(systemName: "questionmark.folder").foregroundColor(.orange).font(.system(size: 13))
                            Text("Sans site").lineLimit(1)
                            Spacer()
                            Text("\(store.emptyCount)").font(.caption).foregroundColor(.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }.tag("")
                    }
                }
                Section(header: Text(store.query.isEmpty ? "Domaines les plus fournis" : "Résultats")) {
                    ForEach(store.sidebarDomains, id: \.name) { d in
                        HStack {
                            Image(systemName: "globe").foregroundColor(.accentColor).font(.system(size: 13))
                            Text(d.name).lineLimit(1)
                            Spacer()
                            Text("\(d.count)").font(.caption).foregroundColor(.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }.tag(d.name)
                    }
                }
            }.listStyle(.sidebar)

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text("\(store.totalCount) comptes · \(store.totalDomains) domaines")
                    .font(.caption).foregroundColor(.secondary)
                if !store.status.isEmpty {
                    Text(store.status).font(.caption2).foregroundColor(.secondary).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
    }
}

// MARK: - Détail

struct DetailView: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.selectedDomain == nil {
                if store.totalCount == 0 { welcomeState } else { dashboard }
            } else {
                header
                Divider()
                HStack {
                    Text("SITE").frame(width: 170, alignment: .leading)
                    Text("EMAIL").frame(maxWidth: .infinity, alignment: .leading)
                    Text("MOT DE PASSE").frame(width: 200, alignment: .leading)
                    Text("").frame(width: 90)
                }.font(.caption2).foregroundColor(.secondary).padding(.horizontal, 16).padding(.vertical, 8)

                List { ForEach(store.detailAccounts) { a in AccountRow(store: store, a: a) } }
                    .listStyle(.inset)

                if store.detailTotal > store.detailAccounts.count {
                    Text("Affichage limité à \(store.detailAccounts.count) sur \(store.detailTotal). Utilise « Exporter » pour tout récupérer.")
                        .font(.caption).foregroundColor(.secondary).padding(.horizontal, 16).padding(.vertical, 6)
                }
            }
        }
    }

    private var welcomeState: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill").font(.system(size: 54)).foregroundColor(.accentColor)
            Text("Bienvenue dans TRIELV").font(.title).bold()
            Text("Importe un ou plusieurs fichiers .txt (format site:email:motdepasse).\nMême de plusieurs Go : l'import se fait en base, sans saturer la mémoire.")
                .multilineTextAlignment(.center).foregroundColor(.secondary)
            Button { let f = FileDialogs.openTxt(); if !f.isEmpty { store.importFiles(f) } } label: {
                Label("Importer un fichier .txt", systemImage: "square.and.arrow.down")
                    .padding(.horizontal, 6).padding(.vertical, 3)
            }.buttonStyle(.borderedProminent).controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Tableau de bord").font(.title2).bold()
                HStack(spacing: 14) {
                    statCard("\(store.totalCount)", "comptes", "person.text.rectangle", .accentColor)
                    statCard("\(store.totalDomains)", "domaines", "globe", .purple)
                    statCard("\(store.topDomainsCache.first?.count ?? 0)", "sur « \(store.topDomainsCache.first?.name ?? "—") »", "chart.bar.fill", .green)
                }
                if !store.topDomainsCache.isEmpty {
                    Text("Domaines les plus fournis").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 10)], spacing: 10) {
                        ForEach(store.topDomainsCache, id: \.name) { d in
                            Button { store.selectDomain(d.name) } label: {
                                HStack {
                                    Image(systemName: "globe").foregroundColor(.accentColor)
                                    Text(d.name).lineLimit(1); Spacer()
                                    Text("\(d.count)").font(.caption).foregroundColor(.secondary)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                Text("Astuce : tape un site dans la recherche à gauche pour le retrouver instantanément.")
                    .font(.caption).foregroundColor(.secondary)
            }.padding(20)
        }
    }

    private func statCard(_ value: String, _ label: String, _ icon: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.system(size: 18)).foregroundColor(color)
            Text(value).font(.system(size: 30, weight: .bold))
            Text(label).font(.caption).foregroundColor(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(store.displayName(store.selectedDomain)).font(.title2).bold()
            Text("· \(store.detailTotal) compte\(store.detailTotal > 1 ? "s" : "")").foregroundColor(.secondary)
            Spacer()
            Button { store.copyDomain() } label: { Label("Tout copier", systemImage: "doc.on.doc") }
            Menu {
                Button("Avec domaine  (site:email:pass)") { store.exportSelected(mode: .full) }
                Button("Sans domaine  (email:pass)") { store.exportSelected(mode: .emailPass) }
                Button("Emails seulement  (sans mot de passe)") { store.exportSelected(mode: .emailOnly) }
            } label: { Label("Exporter", systemImage: "square.and.arrow.up") }
                .menuStyle(.borderlessButton).frame(width: 130)
        }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }
}

struct AccountRow: View {
    @ObservedObject var store: Store
    let a: Account
    var body: some View {
        HStack(spacing: 8) {
            Text(a.site).frame(width: 170, alignment: .leading).lineLimit(1).foregroundColor(.secondary)
            Text(a.email.isEmpty ? "—" : a.email).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).textSelection(.enabled)
            Text(store.isRevealed(a) ? (a.password.isEmpty ? "—" : a.password) : "••••••••")
                .font(.system(.body, design: .monospaced)).frame(width: 200, alignment: .leading).lineLimit(1).textSelection(.enabled)
            HStack(spacing: 10) {
                Button { store.toggleReveal(a) } label: { Image(systemName: store.isRevealed(a) ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless).help("Afficher / masquer")
                Menu {
                    Button("Copier la ligne") { store.copy(a.raw, "Ligne copiée.") }
                    Button("Copier l'email") { store.copy(a.email, "Email copié.") }
                    Button("Copier le mot de passe") { store.copy(a.password, "Mot de passe copié.") }
                } label: { Image(systemName: "doc.on.doc") }.menuStyle(.borderlessButton).frame(width: 34).help("Copier")
            }.frame(width: 90, alignment: .trailing)
        }.padding(.vertical, 2)
    }
}

// MARK: - Mise à jour auto (GitHub Releases)

enum Updater {
    // Flux de mise à jour : dernière release publiée du dépôt public GitHub.
    static let feedURL = URL(string: "https://api.github.com/repos/elviskouame777/trielv/releases/latest")!

    // Modèle interne utilisé par l'UI (inchangé).
    struct Release { let version: String; let url: String; let notes: String? }
    // Schéma renvoyé par l'API GitHub.
    private struct GHAsset: Decodable { let name: String; let browser_download_url: String }
    private struct GHRelease: Decodable { let tag_name: String; let body: String?; let assets: [GHAsset] }

    static func currentVersion() -> String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0" }
    static func isNewer(_ r: String, than l: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let a = parts(r), b = parts(l)
        for i in 0..<max(a.count, b.count) { let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0; if x != y { return x > y } }
        return false
    }

    // Convertit la réponse GitHub en Release (tag "v2.0" -> "2.0", 1er asset .pkg -> url, body -> notes).
    private static func parse(_ data: Data) -> Release? {
        guard let gh = try? JSONDecoder().decode(GHRelease.self, from: data) else { return nil }
        var v = gh.tag_name
        if v.hasPrefix("v") || v.hasPrefix("V") { v.removeFirst() }
        guard let asset = gh.assets.first(where: { $0.name.lowercased().hasSuffix(".pkg") }) else { return nil }
        return Release(version: v, url: asset.browser_download_url, notes: gh.body)
    }

    static func check(silent: Bool, status: ((String) -> Void)? = nil) {
        var req = URLRequest(url: feedURL); req.cachePolicy = .reloadIgnoringLocalCacheData; req.timeoutInterval = 10
        // L'API GitHub exige un User-Agent (générique, aucune donnée personnelle).
        req.setValue("TRIELV-Updater", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                guard let data = data, let rel = parse(data) else {
                    if !silent { alert("Mise à jour", "Impossible de contacter le serveur de mises à jour.") }; status?(""); return
                }
                let cur = currentVersion()
                if isNewer(rel.version, than: cur) { status?("Nouvelle version \(rel.version) disponible."); present(rel) }
                else { if !silent { alert("À jour", "TRIELV \(cur) est déjà la dernière version.") }; status?("") }
            }
        }.resume()
    }
    static func present(_ rel: Release) {
        let a = NSAlert(); a.messageText = "Mise à jour disponible : TRIELV \(rel.version)"
        var info = "Version installée : \(currentVersion())"
        if let n = rel.notes, !n.isEmpty { info += "\n\nNouveautés :\n" + n }
        info += "\n\nTélécharger et installer maintenant ?"; a.informativeText = info
        a.addButton(withTitle: "Télécharger"); a.addButton(withTitle: "Plus tard")
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: rel.url) { download(u, version: rel.version) }
    }
    static func download(_ url: URL, version: String) {
        let dest = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/TRIELV-\(version).pkg")
        URLSession.shared.downloadTask(with: url) { tmp, _, _ in
            DispatchQueue.main.async {
                guard let tmp = tmp else { alert("Erreur", "Le téléchargement a échoué."); return }
                try? FileManager.default.removeItem(at: dest)
                do { try FileManager.default.moveItem(at: tmp, to: dest) } catch { alert("Erreur", "Enregistrement impossible."); return }
                NSWorkspace.shared.open(dest)
            }
        }.resume()
    }
    static func alert(_ t: String, _ m: String) { let a = NSAlert(); a.messageText = t; a.informativeText = m; a.runModal() }
}

// MARK: - Entrée

@main
struct GestionnaireComptesApp: App {
    var body: some Scene { WindowGroup("TRIELV") { RootView() } }
}
