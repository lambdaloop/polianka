use super::{App, ServerEvent};
use crate::tui::backend::RemoteEventState;

pub(in crate::tui::app) fn handle_server_event(
    app: &mut App,
    event: ServerEvent,
    remote: &mut impl RemoteEventState,
) -> bool {
    super::server_events::handle_server_event(app, event, remote)
}
