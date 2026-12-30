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

let notesUpdateScript = """
function main(a) {
    const given = function(k) { return a[k] !== undefined && a[k] !== null; };
    if (!a.note) err('note (id or title substring) is required');
    if (!given('title') && !given('body') && !given('folder')) {
        err('Nothing to update: pass at least one of title, body or folder');
    }
    if (given('title') && !String(a.title).trim()) err('title cannot be empty');
    if (given('folder') && !a.folder) err('folder cannot be empty');

    const Notes = Application('Notes');
    const folders = Notes.folders();
    let dest = null;
    if (given('folder')) {
        let m = folders.filter(function(f){ return f.id() === a.folder; });
        if (!m.length) m = folders.filter(function(f){ return f.name() === a.folder; });
        if (!m.length) err('No Notes folder named: ' + a.folder);
        if (m.length > 1) err('Nothing was changed; pass the folder id, since there are several folders named: ' + a.folder);
        dest = m[0];
    }

    // An id wins over titles. Titles must match one note, since this overwrites it.
    const needle = String(a.note).toLowerCase();
    const byTitle = {};
    let id = null;
    for (const f of folders) {
        const ids = f.notes.id(), names = f.notes.name();
        for (let i = 0; i < ids.length; i++) {
            if (ids[i] === String(a.note)) id = ids[i];
            else if (String(names[i]).toLowerCase().indexOf(needle) !== -1) byTitle[ids[i]] = true;
        }
    }
    if (!id) {
        const hits = Object.keys(byTitle);
        if (!hits.length) err('No note matching: ' + a.note);
        if (hits.length > 1) err('Nothing was changed; pass the note id, since there are ' + hits.length + ' notes matching: ' + a.note);
        id = hits[0];
    }
    const note = Notes.notes.byId(id);
    if (note.passwordProtected()) err('The note is locked with a password, so it cannot be changed');

    if (given('body')) {
        // The first line of the body is the note's title.
        const title = given('title') ? a.title : note.name();
        note.body = '<div><h1>' + esc(title) + '</h1></div>' + textToHtml(a.body);
    } else if (given('title')) {
        note.name = String(a.title);
    }
    const result = { ok: true, id: id, name: note.name(), folder: note.container().name() };
    if (dest && note.container().id() !== dest.id()) {
        try {
            Notes.move(note, {to: dest});
        } catch (e) {
            err((given('body') || given('title') ? 'The note was edited but not moved: ' : 'The note was not moved: ') + e.message);
        }
        result.folder = dest.name();
        // A move to another account can give the note a new id.
        try { if (!Notes.notes.byId(id).exists()) result.id = null; } catch (e) { result.id = null; }
    }
    return result;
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

/// Shared by the scripts that change a message.
private let mailFindMessage = """
function findMessage(Mail, a) {
    if (!a.message_id) err('message_id is required');
    const wanted = Number(a.message_id);
    if (!Number.isInteger(wanted)) err('message_id must be an integer');
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            const hits = mb.messages.whose({id: wanted})();
            if (hits.length) return { message: hits[0], mailbox: mb, account: acc };
        }
    }
    err('No message with id ' + a.message_id);
}

"""

let mailMarkScript = mailFindMessage + """
function main(a) {
    const given = function(k) {
        if (a[k] === undefined || a[k] === null) return false;
        if (typeof a[k] !== 'boolean') err(k + ' must be true or false');
        return true;
    };
    const setRead = given('read'), setFlagged = given('flagged');
    if (!a.message_id) err('message_id is required');
    if (!setRead && !setFlagged) err('Nothing to update: pass read, flagged or both');
    const found = findMessage(Application('Mail'), a);
    const m = found.message;
    if (setRead) m.readStatus = a.read;
    // Flagging again could reset the flag's color.
    if (setFlagged && m.flaggedStatus() !== a.flagged) m.flaggedStatus = a.flagged;
    return {
        id: m.id(),
        subject: m.subject(),
        read: m.readStatus(),
        flagged: m.flaggedStatus(),
        mailbox: found.mailbox.name(),
        account: found.account.name()
    };
}
"""

let mailMoveScript = mailFindMessage + """
function main(a) {
    if (!a.message_id) err('message_id is required');
    if (!a.mailbox) err('mailbox is required');
    const Mail = Application('Mail');
    const found = findMessage(Mail, a);
    let acc = found.account;
    if (a.account) {
        const accounts = Mail.accounts().filter(function(x){ return x.name() === a.account; });
        if (!accounts.length) err('No Mail account named: ' + a.account);
        if (accounts.length > 1) err('Nothing was moved; there are several Mail accounts named: ' + a.account);
        acc = accounts[0];
    }
    const boxes = acc.mailboxes();
    const m = boxes.filter(function(x){ return x.name() === a.mailbox; });
    if (!m.length) {
        err('The account has no mailbox named: ' + a.mailbox + ' (it has: ' +
            boxes.map(function(x){ return x.name(); }).join(', ') + ')');
    }
    if (m.length > 1) err('Nothing was moved; the account has several mailboxes named: ' + a.mailbox);
    const result = {
        ok: true, message_id: found.message.id(), subject: found.message.subject(),
        mailbox: m[0].name(), account: acc.name()
    };
    if (acc.id() !== found.account.id() || m[0].name() !== found.mailbox.name()) {
        Mail.move(found.message, {to: m[0]});
    }
    return result;
}
"""

// Moves to Trash instead of using Mail's delete command, which can erase a
// message for good, depending on the account's settings and where it is.
let mailDeleteScript = mailFindMessage + """
function main(a) {
    if (!a.message_id) err('message_id is required');
    const Mail = Application('Mail');
    const found = findMessage(Mail, a);
    const accountID = found.account.id();
    const trash = Mail.trashMailbox.mailboxes().filter(function(x){ return x.account.id() === accountID; });
    if (trash.length !== 1) err('Nothing was deleted; could not find the Trash mailbox of the account');
    const name = trash[0].name();
    if (found.mailbox.name() === name) err('The message is already in Trash');
    const result = {
        ok: true, message_id: found.message.id(), subject: found.message.subject(),
        mailbox: name, account: found.account.name()
    };
    Mail.move(found.message, {to: found.account.mailboxes.byName(name)});
    return result;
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
