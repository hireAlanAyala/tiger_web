//! What the phases return beyond their own types: a route's `Routed`, a
//! handle's `Outcome` (a cron's or a submitted action's `Submitted`,
//! which has no browser to sign in), and the name of a worker, as a
//! value whose type is its data's (`Worker<D>`), which only the build
//! makes (`worker::refund_payment`). A wrong data type at a dispatch is
//! then a compile error at its line, and so is a name that is no
//! worker. (A worker's `Named` and `Action<D>` are `kissly::worker`'s.)
//!
//! What each phase may return is a sealed trait of the SDK's
//! (`RouteReturn`, `HandleReturn`, `SubmittedReturn`), each with its own
//! error: a handle that returns another type is told which two it may.

use crate::answer::Session;
use crate::data::Out;
use crate::db::refuse;
use crate::failure::Refusal;
use crate::id::Id;

/// What a route passes on: its data, and the id the action is about. A
/// route that returns its data alone (`Option<D>`) passes no id.
///
/// ```
/// # use kissly::prelude::*;
/// # pub struct Cancel {}
/// // match POST /orders/:id/cancel
/// pub fn route(req: &Request) -> Option<Routed<Cancel>> {
///     let id = Id::new(u128::from_str_radix(req.param("id")?, 16).ok()?)?;
///     Some(Routed::new(Cancel {}).id(id))
/// }
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct Routed<D> {
    pub(crate) data: D,
    pub(crate) id: Option<Id>,
}

impl<D> Routed<D> {
    pub fn new(data: D) -> Routed<D> {
        Routed { data, id: None }
    }

    pub fn id(mut self, id: Id) -> Routed<D> {
        self.id = Some(id);
        self
    }
}

mod sealed {
    pub trait Route<D> {}
    pub trait Handle<S> {}
    pub trait Submitted<S> {}
}

/// What a route returns in its `Option`: the action's data `D`, or a
/// `Routed<D>`. Only these two: the SDK implements it, and nothing else
/// can.
#[diagnostic::on_unimplemented(
    message = "a route returns Option<{D}> or Option<Routed<{D}>>, not Option<{Self}>",
    note = "the route's data is the type its action's prefetch, handle and render name: \
            `{D}`; Routed::new(data).id(id) passes an id beside it"
)]
pub trait RouteReturn<D>: sealed::Route<D> {
    #[doc(hidden)]
    fn routed(self) -> Routed<D>;
}

impl<D> sealed::Route<D> for D {}

impl<D> RouteReturn<D> for D {
    fn routed(self) -> Routed<D> {
        Routed::new(self)
    }
}

impl<D> sealed::Route<D> for Routed<D> {}

impl<D> RouteReturn<D> for Routed<D> {
    fn routed(self) -> Routed<D> {
        self
    }
}

/// What a handle returns beyond its status: whether writes are kept
/// under a status that is not `ok`, and a change to the session. A
/// handle that returns its status alone (`S`) keeps nothing and changes
/// no session.
///
/// ```
/// # use kissly::prelude::*;
/// # pub struct Login {}
/// # pub struct User { id: Id }
/// # pub struct Prefetched { user: Option<User> }
/// pub enum Status { Ok, Unknown }
///
/// pub fn handle(ctx: &HandleCtx<Login, Prefetched>, db: &mut WriteDb) -> Outcome<Status> {
///     let Some(user) = &ctx.prefetched.user else {
///         db.execute("INSERT INTO failed_logins (at) VALUES (?1)", params![ctx.now]);
///         // Saved, though the status is not ok.
///         return Outcome::new(Status::Unknown).keep();
///     };
///     Outcome::new(Status::Ok).sign_in(user.id)
/// }
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct Outcome<S> {
    pub(crate) status: S,
    pub(crate) keep: bool,
    pub(crate) session: Session,
}

impl<S> Outcome<S> {
    pub fn new(status: S) -> Outcome<S> {
        Outcome {
            status,
            keep: false,
            session: Session::None,
        }
    }

    /// Saves the handle's writes and runs its dispatches under a status
    /// that is not `ok` (which otherwise fails, so that a refusal never
    /// saves half of what it meant to).
    pub fn keep(mut self) -> Outcome<S> {
        self.keep = true;
        self
    }

    /// Signs `user` in on this browser, once the writes are saved. After
    /// `revoke(user)` of the same user, signs this browser in again.
    #[track_caller]
    pub fn sign_in(mut self, user: Id) -> Outcome<S> {
        self.session = match self.session {
            Session::None => Session::SignIn(user),
            Session::Revoke(revoked) if revoked == user => Session::RevokeSignIn(user),
            _ => session_twice(),
        };
        self
    }

    /// Signs this browser out.
    #[track_caller]
    pub fn sign_out(mut self) -> Outcome<S> {
        self.session = match self.session {
            Session::None => Session::SignOut,
            _ => session_twice(),
        };
        self
    }

    /// Signs `user` out on every browser: every cookie of it issued up to
    /// now names nobody.
    #[track_caller]
    pub fn revoke(mut self, user: Id) -> Outcome<S> {
        self.session = match self.session {
            Session::None => Session::Revoke(user),
            Session::SignIn(signed) if signed == user => Session::RevokeSignIn(user),
            _ => session_twice(),
        };
        self
    }
}

#[track_caller]
fn session_twice() -> Session {
    refuse(Refusal::threw(
        "an outcome changes the session once: sign_in, sign_out or revoke, \
         or revoke and sign_in of one user",
    ))
}

/// What a request's handle returns: its status `S`, or an `Outcome<S>`.
#[diagnostic::on_unimplemented(
    message = "a handle returns its status `{S}` or an Outcome<{S}>, not `{Self}`",
    note = "the status is the type its render's context names: `{S}`"
)]
pub trait HandleReturn<S>: sealed::Handle<S> {
    #[doc(hidden)]
    fn outcome(self) -> Outcome<S>;
}

impl<S> sealed::Handle<S> for S {}

impl<S> HandleReturn<S> for S {
    fn outcome(self) -> Outcome<S> {
        Outcome::new(self)
    }
}

impl<S> sealed::Handle<S> for Outcome<S> {}

impl<S> HandleReturn<S> for Outcome<S> {
    fn outcome(self) -> Outcome<S> {
        self
    }
}

/// What the handle of a cron's run, or of an action a worker named,
/// returns beyond its status. Neither has a browser, so neither can sign
/// one in or out: there is no `sign_in` and no `sign_out`, and the
/// server would refuse them (a cron's handle that writes
/// `Outcome::new(..).sign_out()` does not build). It can keep its writes
/// under a status that is not `ok`, and revoke a user.
///
/// ```
/// # use kissly::prelude::*;
/// # pub struct Refunded { user: Id }
/// # pub struct Prefetched {}
/// pub enum Status { Ok }
///
/// pub fn handle(ctx: &HandleCtx<Refunded, Prefetched>, _: &mut WriteDb) -> Submitted<Status> {
///     Submitted::new(Status::Ok).revoke(ctx.data.user)
/// }
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct Submitted<S> {
    pub(crate) status: S,
    pub(crate) keep: bool,
    pub(crate) revoke: Option<Id>,
}

impl<S> Submitted<S> {
    pub fn new(status: S) -> Submitted<S> {
        Submitted {
            status,
            keep: false,
            revoke: None,
        }
    }

    /// Saves the handle's writes and runs its dispatch under a status
    /// that is not `ok`.
    pub fn keep(mut self) -> Submitted<S> {
        self.keep = true;
        self
    }

    /// Signs `user` out on every browser.
    #[track_caller]
    pub fn revoke(mut self, user: Id) -> Submitted<S> {
        if self.revoke.is_some() {
            refuse(Refusal::threw(
                "an outcome changes the session once: one revoke",
            ));
        }
        self.revoke = Some(user);
        self
    }
}

/// What a cron's or a submitted action's handle returns: its status
/// `S`, or a `Submitted<S>`.
#[diagnostic::on_unimplemented(
    message = "a cron's or a submitted action's handle returns its status `{S}` or a \
               Submitted<{S}>, not `{Self}`",
    note = "it has no browser, so it signs nobody in or out: Submitted has keep() and \
            revoke(user), and no sign_in or sign_out"
)]
pub trait SubmittedReturn<S>: sealed::Submitted<S> {
    #[doc(hidden)]
    fn outcome(self) -> Outcome<S>;
}

impl<S> sealed::Submitted<S> for S {}

impl<S> SubmittedReturn<S> for S {
    fn outcome(self) -> Outcome<S> {
        Outcome::new(self)
    }
}

impl<S> sealed::Submitted<S> for Submitted<S> {}

impl<S> SubmittedReturn<S> for Submitted<S> {
    fn outcome(self) -> Outcome<S> {
        Outcome {
            status: self.status,
            keep: self.keep,
            session: self.revoke.map_or(Session::None, Session::Revoke),
        }
    }
}

/// A worker's name, as a value whose type carries the worker's data
/// type: `db.dispatch(worker::refund_payment, id, &data)`. Only the
/// build makes one.
pub struct Worker<D: 'static> {
    pub(crate) name: &'static str,
    pub(crate) write: fn(&D, &mut Out),
}

impl<D> Clone for Worker<D> {
    fn clone(&self) -> Worker<D> {
        *self
    }
}

impl<D> Copy for Worker<D> {}
