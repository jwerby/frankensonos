use super::{QueueReplacement, addr, is_render_800, play_uri, queue_insert};
use crate::{CoreError, HouseholdState};
use fsonos_proto::content;
use fsonos_proto::control as soap;
use fsonos_proto::didl::{
    AppleMusicKind, AppleMusicRenderParams, DidlObject, apple_music_container_prefix,
    apple_music_params_from_metadata, apple_music_render, apple_music_templates,
};
use fsonos_proto::{ProtoError, Transport};
use fsonos_types::PlayerId;
use std::net::IpAddr;

fn learn_templates<T: Transport + ?Sized>(
    t: &T,
    host: IpAddr,
) -> Result<(Vec<AppleMusicRenderParams>, Vec<DidlObject>), CoreError> {
    let favorites = content::browse_all(t, host, "FV:2")?;
    let mut templates = apple_music_templates(&favorites);
    if templates.is_empty() {
        if let Ok((pos, metadata)) = soap::get_position_info_with_metadata(t, host)
            && let Some(params) = apple_music_params_from_metadata(&pos.uri, &metadata)
        {
            templates.push(params);
        }
        if templates.is_empty()
            && let Ok(media) = soap::get_media_info(t, host)
            && let Some(params) = apple_music_params_from_metadata(&media.uri, &media.uri_metadata)
        {
            templates.push(params);
        }
    }
    Ok((templates, favorites))
}

fn render_candidate<T: Transport + ?Sized>(
    t: &T,
    host: IpAddr,
    kind: AppleMusicKind,
    id: &str,
    title: &str,
    rejected: Option<&(String, String)>,
) -> Result<(String, String), CoreError> {
    let (templates, favorites) = learn_templates(t, host)?;
    let container_prefix = kind
        .is_container()
        .then(|| apple_music_container_prefix(kind, &favorites));
    for params in &templates {
        let rendered = apple_music_render(kind, id, title, params, container_prefix.as_deref());
        if rejected.is_none_or(|prev| prev != &rendered) {
            return Ok(rendered);
        }
    }
    if rejected.is_some() && !templates.is_empty() {
        return Err(CoreError::RenderParamsStale);
    }
    Err(CoreError::NoAppleMusicFavorite)
}

pub fn play_apple_music<T: Transport + ?Sized>(
    t: &T,
    households: &[HouseholdState],
    coordinator: &PlayerId,
    source_uri: &str,
    title: &str,
    receipt: bool,
) -> Result<Option<QueueReplacement>, CoreError> {
    let Some((kind, id)) = AppleMusicKind::parse(source_uri) else {
        return Err(ProtoError::Malformed("unsupported Apple Music source URI".into()).into());
    };
    let host = addr(households, coordinator)?;
    if kind.is_container() {
        let source = |rejected: Option<&(String, String)>| {
            render_candidate(t, host, kind, id, title, rejected)
        };
        let replacement = crate::queue_source::replace_recovering(
            t,
            households,
            coordinator,
            true,
            receipt,
            source,
        )?;
        return Ok(receipt.then_some(replacement));
    }

    let initial = render_candidate(t, host, kind, id, title, None)?;
    match play_uri(t, households, coordinator, &initial.0, &initial.1) {
        Err(error) if is_render_800(&error) => {
            let refreshed = render_candidate(t, host, kind, id, title, Some(&initial))?;
            match play_uri(t, households, coordinator, &refreshed.0, &refreshed.1) {
                Err(error) if is_render_800(&error) => Err(CoreError::RenderParamsStale),
                other => other.map(|()| None),
            }
        }
        other => other.map(|()| None),
    }
}

pub fn enqueue_apple_music<T: Transport + ?Sized>(
    t: &T,
    households: &[HouseholdState],
    coordinator: &PlayerId,
    source_uri: &str,
    title: &str,
    next: bool,
) -> Result<super::Queued, CoreError> {
    let Some((kind, id)) = AppleMusicKind::parse(source_uri) else {
        return Err(ProtoError::Malformed("unsupported Apple Music source URI".into()).into());
    };
    if !kind.is_queueable() {
        return Err(ProtoError::Malformed(
            "Apple Music radio stations cannot be queued; play them directly".into(),
        )
        .into());
    }
    let host = addr(households, coordinator)?;
    let add = |(uri, metadata): &(String, String)| {
        queue_insert::enqueue(
            t,
            host,
            coordinator,
            &queue_insert::Request {
                source_uri,
                uri,
                metadata,
                next,
            },
            None,
        )
    };
    let initial = render_candidate(t, host, kind, id, title, None)?;
    match add(&initial) {
        Err(error) if is_render_800(&error) => {
            let refreshed = render_candidate(t, host, kind, id, title, Some(&initial))?;
            match add(&refreshed) {
                Err(error) if is_render_800(&error) => Err(CoreError::RenderParamsStale),
                other => other,
            }
        }
        other => other,
    }
}
