/// Vartalap v3 transport layer.
///
/// Two adapters per `docs/SPIKE_B_SYNC.md` §7a:
/// - [WsTransport] for opaque chat-content envelopes (WS wire).
/// - [RestTransport] for server-state mutations (REST wire).
///
/// Both normalize their outcomes into [AckFrame] so the sync scheduler
/// handles them uniformly. Neither retries, rolls back, or dedups —
/// those concerns live in `vartalap_sync`.
///
/// [AuthClient] implements `AUTH_CONTRACT.md` — OTP, session refresh,
/// profile/contact reads, push topic registration, account delete,
/// phone rebind. It also implements [AuthTokenProvider] so transport
/// adapters can pull the current accesskey without a circular dep.
library vartalap_transport;

export 'src/ack.dart';
export 'src/app_build.dart' show AppBuild, AppBuildClient;
export 'src/asset_client.dart' show AssetClient, PresignedUpload;
export 'src/asset_transport.dart' show AssetUploadTransport;
export 'src/auth_client.dart'
    show
        AuthClient,
        AuthClientException,
        ContactMatch,
        OtpSendResult,
        OtpSms,
        OtpVerifyResult,
        SessionRefreshResult,
        UsernameAvailability;
export 'src/auth_token_provider.dart' show AuthTokenProvider, attestationHeader;
export 'src/dm_channel_id.dart' show dmChannelId, isDmChannelId;
export 'src/device_keys.dart'
    show
        E2eePreKey,
        E2eeSignedPreKey,
        E2eeKeyUpload,
        E2eeDeviceBundle,
        E2eeKeyPublication,
        E2eeKeyClaim;
export 'src/ops_transport.dart' show OpsTransport;
export 'src/rest_transport.dart' show RestTransport, classifyHttpStatus;
export 'src/transport.dart'
    show FramedOp, OutboundFrame, Transport, TransportState;
export 'src/wire.dart'
    show
        FrameClass,
        kEnvelopeFlagAgain,
        kEnvelopeFlagSilent,
        InboundEnvelope,
        opIdUserId,
        userIdBytes,
        userIdText,
        uuidBytes,
        uuidText,
        wireEnvelope;
export 'src/ws_transport.dart' show WsTransport;
