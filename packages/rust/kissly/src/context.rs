//! What each phase is given, by type (piece 8): a context of the CALL's
//! values and nothing else, and for some phases a `db`
//! (`kissly::db`).
//!
//! | Phase | Given | Has no |
//! |---|---|---|
//! | route | `&Request` | `db`, context |
//! | prefetch | `&PrefetchCtx<D>`, `&mut PrefetchDb` | rows: none exist yet |
//! | handle | `&HandleCtx<D, P>`, `&mut WriteDb` | read: rows are immutable |
//! | a cron's, a submitted action's handle | the same; returns `S` or `Submitted<S>` | sign-in |
//! | render | `&RenderCtx<D, P, S>` | `db` |
//! | a live action's | `LivePrefetchCtx`, `LiveHandleCtx`, `LiveRenderCtx` | `now`, `random` |
//! | a live action's handle | `&LiveHandleCtx<D, P>` alone; returns `S` | `db`, session |
//! | worker | `&WorkerCtx<D>`, `&mut WorkerDb` (`kissly::worker`) | `now`, `random` |
//!
//! Every phase of one action is given the same values: the action's
//! name (`action`), its `id`, its data, its time, who is asking, its
//! randomness and its order of dispatch. Each context is
//! `non_exhaustive`, so only the SDK makes one, and nothing in it reaches
//! the clock, the operating system's randomness or the database.
//!
//! A live action's handle is given no `db` (it answers a GET, which
//! only reads) and returns its status alone.

use crate::call::{Context, DispatchOrder};
use crate::id::Id;
use crate::random::Draws;

/// A cron's data, and any action's that takes none: `{}`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NoData;

/// What a prefetch is given beside its `db`.
#[non_exhaustive]
pub struct PrefetchCtx<D> {
    /// The action's name, as its annotation writes it (`add_todo`).
    pub action: &'static str,
    /// The id its route gave, or none.
    pub id: Option<Id>,
    pub data: D,
    /// The action's time, milliseconds since the Unix epoch: the same in
    /// every phase of the action. Not an ordering, and not unique.
    pub now: i64,
    /// The browser's id; none for a cron's run and an action a worker
    /// named.
    pub visitor: Option<Id>,
    /// The user signed in on that browser, or none.
    pub user: Option<Id>,
    /// The action's randomness, drawn by name: the same draw gives the
    /// same value in every phase, and when the action is replayed. Each
    /// phase is given its own: a name once in it, at most `DRAWS_MAX`
    /// draws (`kissly::random`).
    pub random: Draws,
    /// Which call of which page started the action, or none.
    pub dispatch: Option<DispatchOrder>,
}

/// What a handle is given beside its `db`: the prefetch's struct, with
/// the rows the server read.
#[non_exhaustive]
pub struct HandleCtx<D, P> {
    pub action: &'static str,
    pub id: Option<Id>,
    pub data: D,
    pub prefetched: P,
    pub now: i64,
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    pub random: Draws,
    pub dispatch: Option<DispatchOrder>,
}

/// What a render is given: the handle's, and its status.
#[non_exhaustive]
pub struct RenderCtx<D, P, S> {
    pub action: &'static str,
    pub id: Option<Id>,
    pub data: D,
    pub prefetched: P,
    pub status: S,
    pub now: i64,
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    pub random: Draws,
    pub dispatch: Option<DispatchOrder>,
}

/// A live action's prefetch context (`// live`): its page is rendered
/// again whenever a table its queries read is written, and is sent
/// only when it differs, so it has no `now` and no `random`, which
/// would differ every time (piece 12.2).
#[non_exhaustive]
pub struct LivePrefetchCtx<D> {
    pub action: &'static str,
    pub id: Option<Id>,
    pub data: D,
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    pub dispatch: Option<DispatchOrder>,
}

/// A live action's handle context: no `now`, no `random`.
#[non_exhaustive]
pub struct LiveHandleCtx<D, P> {
    pub action: &'static str,
    pub id: Option<Id>,
    pub data: D,
    pub prefetched: P,
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    pub dispatch: Option<DispatchOrder>,
}

/// A live action's render context: no `now`, no `random`.
#[non_exhaustive]
pub struct LiveRenderCtx<D, P, S> {
    pub action: &'static str,
    pub id: Option<Id>,
    pub data: D,
    pub prefetched: P,
    pub status: S,
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    pub dispatch: Option<DispatchOrder>,
}

/// The values every phase of one action is given, from its CALL.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Given {
    pub action: &'static str,
    pub id: Option<Id>,
    pub context: Context,
}

impl Given {
    pub(crate) fn prefetch<D>(&self, data: D) -> PrefetchCtx<D> {
        PrefetchCtx {
            action: self.action,
            id: self.id,
            data,
            now: self.context.now_ms,
            visitor: self.context.visitor,
            user: self.context.user,
            random: Draws::new(self.context.seed),
            dispatch: self.context.dispatch,
        }
    }

    pub(crate) fn handle<D, P>(&self, data: D, prefetched: P) -> HandleCtx<D, P> {
        HandleCtx {
            action: self.action,
            id: self.id,
            data,
            prefetched,
            now: self.context.now_ms,
            visitor: self.context.visitor,
            user: self.context.user,
            random: Draws::new(self.context.seed),
            dispatch: self.context.dispatch,
        }
    }

    pub(crate) fn live_prefetch<D>(&self, data: D) -> LivePrefetchCtx<D> {
        LivePrefetchCtx {
            action: self.action,
            id: self.id,
            data,
            visitor: self.context.visitor,
            user: self.context.user,
            dispatch: self.context.dispatch,
        }
    }

    pub(crate) fn live_handle<D, P>(&self, data: D, prefetched: P) -> LiveHandleCtx<D, P> {
        LiveHandleCtx {
            action: self.action,
            id: self.id,
            data,
            prefetched,
            visitor: self.context.visitor,
            user: self.context.user,
            dispatch: self.context.dispatch,
        }
    }
}

impl<D, P> HandleCtx<D, P> {
    /// The render's context: the same values, and the handle's status.
    pub(crate) fn render<S>(self, status: S) -> RenderCtx<D, P, S> {
        let HandleCtx {
            action,
            id,
            data,
            prefetched,
            now,
            visitor,
            user,
            random,
            dispatch,
        } = self;
        RenderCtx {
            action,
            id,
            data,
            prefetched,
            status,
            now,
            visitor,
            user,
            // The render is a phase of its own: its own draws.
            random: Draws::new(random.seed()),
            dispatch,
        }
    }
}

impl<D, P> LiveHandleCtx<D, P> {
    pub(crate) fn render<S>(self, status: S) -> LiveRenderCtx<D, P, S> {
        let LiveHandleCtx {
            action,
            id,
            data,
            prefetched,
            visitor,
            user,
            dispatch,
        } = self;
        LiveRenderCtx {
            action,
            id,
            data,
            prefetched,
            status,
            visitor,
            user,
            dispatch,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Given;
    use crate::Id;
    use crate::call::{Context, DispatchOrder};
    use std::num::NonZeroU32;

    #[test]
    fn every_phase_the_same_values() {
        let given = Given {
            action: "add_todo",
            id: Id::new(5),
            context: Context {
                now_ms: 1_765_000_000_123,
                visitor: Id::new(1),
                user: Id::new(2),
                seed: [9; 32],
                dispatch: Some(DispatchOrder {
                    page: Id::new(3).unwrap(),
                    order: NonZeroU32::new(4).unwrap(),
                }),
            },
        };
        let prefetch = given.prefetch("data");
        let render = given.handle("data", 7u8).render("ok");
        assert!(prefetch.action == "add_todo" && render.action == "add_todo");
        assert!(prefetch.id == render.id && render.id == Id::new(5));
        assert!(prefetch.now == render.now && render.now == 1_765_000_000_123);
        assert!(prefetch.visitor == render.visitor && prefetch.user == render.user);
        assert!(prefetch.dispatch == render.dispatch);
        assert!(prefetch.random.id("a") == render.random.id("a"));
        assert!(render.prefetched == 7 && render.status == "ok" && render.data == "data");
        let live = given.live_handle("data", 7u8).render("ok");
        assert!(live.visitor == render.visitor && live.dispatch == render.dispatch);
        assert!(given.live_prefetch(1).id == Id::new(5));
    }
}
