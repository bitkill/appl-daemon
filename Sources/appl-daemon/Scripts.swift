// JXA script bodies — one `main(a)` per tool, for the apps EventKit doesn't cover. `a` is the parsed JSON args.
// These run on the Mac via osascript; a and app objects are Apple-event bridges.

// MARK: Notes

let notesFoldersScript = """
function main(a) {
    const Notes = Application('Notes');
    return Notes.folders().map(function(f) {
        return { id: f.id(), name: f.name(), count: f.notes().length };
    });
}
"""

let notesListScript = """
function main(a) {
    const Notes = Application('Notes');
    const limit = a.limit || 20;
    let folders = Notes.folders();
    if (a.folder) {
        folders = folders.filter(function(f){ return f.name() === a.folder; });
        if (!folders.length) err('No Notes folder named: ' + a.folder);
    }
    let notes = [];
    for (const f of folders) {
        for (const n of f.notes()) notes.push([f, n]);
    }
    const q = a.search ? String(a.search).toLowerCase() : null;
    if (q) {
        notes = notes.filter(function(fn) {
            const n = fn[1];
            return n.name().toLowerCase().indexOf(q) !== -1 ||
                   String(n.plaintext()).toLowerCase().indexOf(q) !== -1;
        });
    }
    notes.sort(function(x, y) { return y[1].modificationDate() - x[1].modificationDate(); });
    notes = notes.slice(0, limit);
    return notes.map(function(fn) {
        const f = fn[0], n = fn[1];
        const text = String(n.plaintext() || '');
        return {
            folder: f.name(),
            id: n.id(),
            name: n.name(),
            created: iso(n.creationDate()),
            modified: iso(n.modificationDate()),
            preview: text.slice(0, 400)
        };
    });
}
"""

let notesCreateScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Notes = Application('Notes');
    let dest;
    if (a.folder) {
        const m = Notes.folders().filter(function(f){ return f.name() === a.folder; });
        if (!m.length) err('No Notes folder named: ' + a.folder);
        dest = m[0];
    } else {
        dest = Notes.folders()[0];
    }
    const note = Notes.Note({name: a.title, body: textToHtml(a.body || '')});
    dest.notes.push(note);
    return { ok: true, id: note.id(), name: note.name(), folder: dest.name() };
}
"""

let notesAppendScript = """
function main(a) {
    if (!a.note) err('note (id or title substring) is required');
    const Notes = Application('Notes');
    let note = null;
    const needle = String(a.note).toLowerCase();
    for (const f of Notes.folders()) {
        for (const n of f.notes()) {
            if (String(n.id()) === String(a.note) ||
                n.name().toLowerCase().indexOf(needle) !== -1) { note = n; break; }
        }
        if (note) break;
    }
    if (!note) err('No note matching: ' + a.note);
    note.body = String(note.body() || '') + textToHtml(a.text || '');
    return { ok: true, name: note.name() };
}
"""

let notesDeleteScript = """
function main(a) {
    if (!a.note) err('note (id or title substring) is required');
    const Notes = Application('Notes');
    let note = null;
    const needle = String(a.note).toLowerCase();
    for (const f of Notes.folders()) {
        for (const n of f.notes()) {
            if (String(n.id()) === String(a.note) ||
                n.name().toLowerCase().indexOf(needle) !== -1) { note = n; break; }
        }
        if (note) break;
    }
    if (!note) err('No note matching: ' + a.note);
    const name = note.name();
    Notes.delete(note);
    return { ok: true, deleted: name };
}
"""

// MARK: Messages

let messagesChatsScript = """
function main(a) {
    const Msgs = Application('Messages');
    const limit = a.limit || 20;
    return Msgs.chats().slice(0, limit).map(function(c) {
        let participants = [];
        try { participants = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        return { id: c.id(), name: c.name(), participants: participants };
    });
}
"""

let messagesReadScript = """
function main(a) {
    if (!a.chat) err('chat (id, chat name, or participant phone/name) is required');
    const Msgs = Application('Messages');
    const limit = a.limit || 20;
    const needle = String(a.chat).toLowerCase();
    let chat = null;
    const chats = Msgs.chats();
    for (const c of chats) {
        if (String(c.id()) === String(a.chat) || c.name() === a.chat) { chat = c; break; }
        let names = [];
        try { names = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        if (names.some(function(n){ return n === a.chat || n.indexOf(needle) !== -1; })) { chat = c; break; }
    }
    if (!chat) err('No chat matching: ' + a.chat);
    const msgs = chat.messages().map(function(m) {
        let sender = '';
        try { sender = m.sender().name(); } catch (e) {}
        return { text: m.text(), date: iso(m.date()), from: sender };
    });
    msgs.sort(function(x, y){ return x.date < y.date ? -1 : 1; });
    return { chat: chat.name(), messages: msgs.slice(-limit) };
}
"""

let messagesSendScript = """
function main(a) {
    if (!a.to) err('to (phone number or chat participant) is required');
    if (!a.text) err('text is required');
    const Msgs = Application('Messages');
    let chat = null;
    const chats = Msgs.chats();
    for (const c of chats) {
        if (c.name() === a.to) { chat = c; break; }
        let names = [];
        try { names = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        if (names.indexOf(a.to) !== -1) { chat = c; break; }
    }
    if (chat) {
        Msgs.send(a.text, {to: chat});
        return { ok: true, chat: chat.name(), to: a.to };
    }
    // No existing chat: send to a buddy over iMessage.
    const im = Msgs.services().filter(function(s){ return s.serviceType() === 'iMessage'; });
    const svc = im.length ? im[0] : Msgs.services()[0];
    if (!svc) err('Messages has no service configured');
    const buddy = svc.buddies.byName(a.to)();
    Msgs.send(a.text, {to: buddy});
    return { ok: true, to: a.to, service: svc.name() };
}
"""

// MARK: Mail

let mailUnreadScript = """
function main(a) {
    const Mail = Application('Mail');
    const limit = a.limit || 20;
    const out = [];
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            if (mb.name() !== 'INBOX') continue;
            const unread = mb.messages.whose({readStatus: false})();
            for (const m of unread.slice(0, limit)) {
                out.push({
                    account: acc.name(),
                    mailbox: mb.name(),
                    id: m.id(),
                    subject: m.subject(),
                    sender: m.sender(),
                    date_received: iso(m.dateReceived())
                });
            }
            if (out.length >= limit) return out.slice(0, limit);
        }
    }
    return out;
}
"""

let mailReadScript = """
function main(a) {
    if (!a.message_id) err('message_id is required');
    const Mail = Application('Mail');
    const wanted = Number(a.message_id);
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            const hits = mb.messages.whose({id: wanted})();
            if (!hits.length) continue;
            const m = hits[0];
            return {
                id: m.id(),
                subject: m.subject(),
                sender: m.sender(),
                date_received: iso(m.dateReceived()),
                read: m.readStatus(),
                mailbox: mb.name(),
                account: acc.name(),
                content: String(m.content())
            };
        }
    }
    err('No message with id ' + a.message_id);
}
"""

let mailSearchScript = """
function main(a) {
    if (!a.query) err('query is required');
    const Mail = Application('Mail');
    const limit = a.limit || 20;
    const out = [];
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            if (mb.name() !== 'INBOX') continue;
            const hits = mb.messages.whose({subject: {_contains: a.query}})();
            for (const m of hits.slice(0, limit)) {
                out.push({
                    id: m.id(),
                    mailbox: mb.name(),
                    account: acc.name(),
                    subject: m.subject(),
                    sender: m.sender(),
                    date_received: iso(m.dateReceived())
                });
            }
        }
    }
    return out.slice(0, limit);
}
"""

let mailSendScript = """
function main(a) {
    if (!a.to) err('to (email address) is required');
    if (!a.subject) err('subject is required');
    const Mail = Application('Mail');
    const msg = Mail.OutgoingMessage().make();
    msg.subject = a.subject;
    msg.content = a.body || '';
    msg.toRecipients.push(Mail.ToRecipient({address: a.to}));
    Mail.send(msg);
    return { ok: true, to: a.to, subject: a.subject };
}
"""

// MARK: Escape hatch

let appleRunScript = """
function main(a) {
    if (!a.javascript) err('javascript is required');
    const fn = new Function('a', 'esc', 'textToHtml', 'iso', a.javascript);
    const r = fn(a.args || {}, esc, textToHtml, iso);
    return (r === undefined) ? { ok: true } : r;
}
"""
