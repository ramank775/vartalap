// This is a generated file - do not edit.
//
// Generated from v3-server-event-payload.proto.

// @dart = 3.3

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names
// ignore_for_file: curly_braces_in_flow_control_structures
// ignore_for_file: deprecated_member_use_from_same_package, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_relative_imports
// ignore_for_file: unused_import

import 'dart:convert' as $convert;
import 'dart:core' as $core;
import 'dart:typed_data' as $typed_data;

@$core.Deprecated('Use serverEventTypeDescriptor instead')
const ServerEventType$json = {
  '1': 'ServerEventType',
  '2': [
    {'1': 'SERVER_EVENT_UNSPECIFIED', '2': 0},
    {'1': 'CHANNEL_CREATED', '2': 1},
    {'1': 'CHANNEL_MEMBER_ADDED', '2': 2},
    {'1': 'CHANNEL_MEMBER_REMOVED', '2': 3},
    {'1': 'CHANNEL_EDITED', '2': 4},
    {'1': 'CHANNEL_DELETED', '2': 5},
    {'1': 'PROFILE_EDITED', '2': 6},
    {'1': 'USERNAME_CHANGED', '2': 7},
    {'1': 'MESSAGE_STATE_CHANGED', '2': 8},
    {'1': 'TYPING', '2': 9},
    {'1': 'INVITE_SENT', '2': 20},
    {'1': 'INVITE_ANSWERED', '2': 21},
    {'1': 'PRESENCE', '2': 50},
    {'1': 'CONTACT_JOINED', '2': 60},
  ],
};

/// Descriptor for `ServerEventType`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List serverEventTypeDescriptor = $convert.base64Decode(
    'Cg9TZXJ2ZXJFdmVudFR5cGUSHAoYU0VSVkVSX0VWRU5UX1VOU1BFQ0lGSUVEEAASEwoPQ0hBTk'
    '5FTF9DUkVBVEVEEAESGAoUQ0hBTk5FTF9NRU1CRVJfQURERUQQAhIaChZDSEFOTkVMX01FTUJF'
    'Ul9SRU1PVkVEEAMSEgoOQ0hBTk5FTF9FRElURUQQBBITCg9DSEFOTkVMX0RFTEVURUQQBRISCg'
    '5QUk9GSUxFX0VESVRFRBAGEhQKEFVTRVJOQU1FX0NIQU5HRUQQBxIZChVNRVNTQUdFX1NUQVRF'
    'X0NIQU5HRUQQCBIKCgZUWVBJTkcQCRIPCgtJTlZJVEVfU0VOVBAUEhMKD0lOVklURV9BTlNXRV'
    'JFRBAVEgwKCFBSRVNFTkNFEDISEgoOQ09OVEFDVF9KT0lORUQQPA==');

@$core.Deprecated('Use messageStateValueDescriptor instead')
const MessageStateValue$json = {
  '1': 'MessageStateValue',
  '2': [
    {'1': 'MESSAGE_STATE_UNSPECIFIED', '2': 0},
    {'1': 'MESSAGE_STATE_DELIVERED', '2': 1},
    {'1': 'MESSAGE_STATE_READ', '2': 2},
    {'1': 'MESSAGE_STATE_REJECTED', '2': 3},
  ],
};

/// Descriptor for `MessageStateValue`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List messageStateValueDescriptor = $convert.base64Decode(
    'ChFNZXNzYWdlU3RhdGVWYWx1ZRIdChlNRVNTQUdFX1NUQVRFX1VOU1BFQ0lGSUVEEAASGwoXTU'
    'VTU0FHRV9TVEFURV9ERUxJVkVSRUQQARIWChJNRVNTQUdFX1NUQVRFX1JFQUQQAhIaChZNRVNT'
    'QUdFX1NUQVRFX1JFSkVDVEVEEAM=');

@$core.Deprecated('Use inviteAnswerDescriptor instead')
const InviteAnswer$json = {
  '1': 'InviteAnswer',
  '2': [
    {'1': 'INVITE_ANSWER_UNSPECIFIED', '2': 0},
    {'1': 'INVITE_ACCEPTED', '2': 1},
    {'1': 'INVITE_DECLINED', '2': 2},
    {'1': 'INVITE_CANCELED', '2': 3},
  ],
};

/// Descriptor for `InviteAnswer`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List inviteAnswerDescriptor = $convert.base64Decode(
    'CgxJbnZpdGVBbnN3ZXISHQoZSU5WSVRFX0FOU1dFUl9VTlNQRUNJRklFRBAAEhMKD0lOVklURV'
    '9BQ0NFUFRFRBABEhMKD0lOVklURV9ERUNMSU5FRBACEhMKD0lOVklURV9DQU5DRUxFRBAD');

@$core.Deprecated('Use serverEventPayloadDescriptor instead')
const ServerEventPayload$json = {
  '1': 'ServerEventPayload',
  '2': [
    {'1': 'version', '3': 1, '4': 1, '5': 13, '10': 'version'},
    {
      '1': 'type',
      '3': 2,
      '4': 1,
      '5': 14,
      '6': '.vartalap.v3.payload.ServerEventType',
      '10': 'type'
    },
    {
      '1': 'channel_created',
      '3': 10,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ChannelCreated',
      '9': 0,
      '10': 'channelCreated'
    },
    {
      '1': 'member_added',
      '3': 11,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ChannelMemberAdded',
      '9': 0,
      '10': 'memberAdded'
    },
    {
      '1': 'member_removed',
      '3': 12,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ChannelMemberRemoved',
      '9': 0,
      '10': 'memberRemoved'
    },
    {
      '1': 'channel_edited',
      '3': 13,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ChannelEdited',
      '9': 0,
      '10': 'channelEdited'
    },
    {
      '1': 'channel_deleted',
      '3': 14,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ChannelDeleted',
      '9': 0,
      '10': 'channelDeleted'
    },
    {
      '1': 'profile_edited',
      '3': 15,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ProfileEdited',
      '9': 0,
      '10': 'profileEdited'
    },
    {
      '1': 'username_changed',
      '3': 16,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.UsernameChanged',
      '9': 0,
      '10': 'usernameChanged'
    },
    {
      '1': 'message_state_changed',
      '3': 17,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.MessageStateChanged',
      '9': 0,
      '10': 'messageStateChanged'
    },
    {
      '1': 'typing',
      '3': 18,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.Typing',
      '9': 0,
      '10': 'typing'
    },
    {
      '1': 'invite_sent',
      '3': 80,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.InviteSent',
      '9': 0,
      '10': 'inviteSent'
    },
    {
      '1': 'invite_answered',
      '3': 81,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.InviteAnswered',
      '9': 0,
      '10': 'inviteAnswered'
    },
    {
      '1': 'presence',
      '3': 140,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.Presence',
      '9': 0,
      '10': 'presence'
    },
    {
      '1': 'contact_joined',
      '3': 150,
      '4': 1,
      '5': 11,
      '6': '.vartalap.v3.payload.ContactJoined',
      '9': 0,
      '10': 'contactJoined'
    },
  ],
  '8': [
    {'1': 'body'},
  ],
};

/// Descriptor for `ServerEventPayload`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List serverEventPayloadDescriptor = $convert.base64Decode(
    'ChJTZXJ2ZXJFdmVudFBheWxvYWQSGAoHdmVyc2lvbhgBIAEoDVIHdmVyc2lvbhI4CgR0eXBlGA'
    'IgASgOMiQudmFydGFsYXAudjMucGF5bG9hZC5TZXJ2ZXJFdmVudFR5cGVSBHR5cGUSTgoPY2hh'
    'bm5lbF9jcmVhdGVkGAogASgLMiMudmFydGFsYXAudjMucGF5bG9hZC5DaGFubmVsQ3JlYXRlZE'
    'gAUg5jaGFubmVsQ3JlYXRlZBJMCgxtZW1iZXJfYWRkZWQYCyABKAsyJy52YXJ0YWxhcC52My5w'
    'YXlsb2FkLkNoYW5uZWxNZW1iZXJBZGRlZEgAUgttZW1iZXJBZGRlZBJSCg5tZW1iZXJfcmVtb3'
    'ZlZBgMIAEoCzIpLnZhcnRhbGFwLnYzLnBheWxvYWQuQ2hhbm5lbE1lbWJlclJlbW92ZWRIAFIN'
    'bWVtYmVyUmVtb3ZlZBJLCg5jaGFubmVsX2VkaXRlZBgNIAEoCzIiLnZhcnRhbGFwLnYzLnBheW'
    'xvYWQuQ2hhbm5lbEVkaXRlZEgAUg1jaGFubmVsRWRpdGVkEk4KD2NoYW5uZWxfZGVsZXRlZBgO'
    'IAEoCzIjLnZhcnRhbGFwLnYzLnBheWxvYWQuQ2hhbm5lbERlbGV0ZWRIAFIOY2hhbm5lbERlbG'
    'V0ZWQSSwoOcHJvZmlsZV9lZGl0ZWQYDyABKAsyIi52YXJ0YWxhcC52My5wYXlsb2FkLlByb2Zp'
    'bGVFZGl0ZWRIAFINcHJvZmlsZUVkaXRlZBJRChB1c2VybmFtZV9jaGFuZ2VkGBAgASgLMiQudm'
    'FydGFsYXAudjMucGF5bG9hZC5Vc2VybmFtZUNoYW5nZWRIAFIPdXNlcm5hbWVDaGFuZ2VkEl4K'
    'FW1lc3NhZ2Vfc3RhdGVfY2hhbmdlZBgRIAEoCzIoLnZhcnRhbGFwLnYzLnBheWxvYWQuTWVzc2'
    'FnZVN0YXRlQ2hhbmdlZEgAUhNtZXNzYWdlU3RhdGVDaGFuZ2VkEjUKBnR5cGluZxgSIAEoCzIb'
    'LnZhcnRhbGFwLnYzLnBheWxvYWQuVHlwaW5nSABSBnR5cGluZxJCCgtpbnZpdGVfc2VudBhQIA'
    'EoCzIfLnZhcnRhbGFwLnYzLnBheWxvYWQuSW52aXRlU2VudEgAUgppbnZpdGVTZW50Ek4KD2lu'
    'dml0ZV9hbnN3ZXJlZBhRIAEoCzIjLnZhcnRhbGFwLnYzLnBheWxvYWQuSW52aXRlQW5zd2VyZW'
    'RIAFIOaW52aXRlQW5zd2VyZWQSPAoIcHJlc2VuY2UYjAEgASgLMh0udmFydGFsYXAudjMucGF5'
    'bG9hZC5QcmVzZW5jZUgAUghwcmVzZW5jZRJMCg5jb250YWN0X2pvaW5lZBiWASABKAsyIi52YX'
    'J0YWxhcC52My5wYXlsb2FkLkNvbnRhY3RKb2luZWRIAFINY29udGFjdEpvaW5lZEIGCgRib2R5');

@$core.Deprecated('Use channelCreatedDescriptor instead')
const ChannelCreated$json = {
  '1': 'ChannelCreated',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'kind', '3': 2, '4': 1, '5': 9, '10': 'kind'},
    {'1': 'name', '3': 3, '4': 1, '5': 9, '10': 'name'},
    {'1': 'members', '3': 4, '4': 3, '5': 9, '10': 'members'},
    {'1': 'creator', '3': 5, '4': 1, '5': 9, '10': 'creator'},
    {'1': 'created_at_ms', '3': 6, '4': 1, '5': 4, '10': 'createdAtMs'},
  ],
};

/// Descriptor for `ChannelCreated`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List channelCreatedDescriptor = $convert.base64Decode(
    'Cg5DaGFubmVsQ3JlYXRlZBIdCgpjaGFubmVsX2lkGAEgASgJUgljaGFubmVsSWQSEgoEa2luZB'
    'gCIAEoCVIEa2luZBISCgRuYW1lGAMgASgJUgRuYW1lEhgKB21lbWJlcnMYBCADKAlSB21lbWJl'
    'cnMSGAoHY3JlYXRvchgFIAEoCVIHY3JlYXRvchIiCg1jcmVhdGVkX2F0X21zGAYgASgEUgtjcm'
    'VhdGVkQXRNcw==');

@$core.Deprecated('Use channelMemberAddedDescriptor instead')
const ChannelMemberAdded$json = {
  '1': 'ChannelMemberAdded',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'members', '3': 2, '4': 3, '5': 9, '10': 'members'},
    {'1': 'added_at_ms', '3': 3, '4': 1, '5': 4, '10': 'addedAtMs'},
    {'1': 'role', '3': 4, '4': 1, '5': 9, '10': 'role'},
  ],
};

/// Descriptor for `ChannelMemberAdded`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List channelMemberAddedDescriptor = $convert.base64Decode(
    'ChJDaGFubmVsTWVtYmVyQWRkZWQSHQoKY2hhbm5lbF9pZBgBIAEoCVIJY2hhbm5lbElkEhgKB2'
    '1lbWJlcnMYAiADKAlSB21lbWJlcnMSHgoLYWRkZWRfYXRfbXMYAyABKARSCWFkZGVkQXRNcxIS'
    'CgRyb2xlGAQgASgJUgRyb2xl');

@$core.Deprecated('Use channelMemberRemovedDescriptor instead')
const ChannelMemberRemoved$json = {
  '1': 'ChannelMemberRemoved',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'member', '3': 2, '4': 1, '5': 9, '10': 'member'},
    {'1': 'removed_at_ms', '3': 3, '4': 1, '5': 4, '10': 'removedAtMs'},
  ],
};

/// Descriptor for `ChannelMemberRemoved`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List channelMemberRemovedDescriptor = $convert.base64Decode(
    'ChRDaGFubmVsTWVtYmVyUmVtb3ZlZBIdCgpjaGFubmVsX2lkGAEgASgJUgljaGFubmVsSWQSFg'
    'oGbWVtYmVyGAIgASgJUgZtZW1iZXISIgoNcmVtb3ZlZF9hdF9tcxgDIAEoBFILcmVtb3ZlZEF0'
    'TXM=');

@$core.Deprecated('Use channelEditedDescriptor instead')
const ChannelEdited$json = {
  '1': 'ChannelEdited',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'name', '3': 2, '4': 1, '5': 9, '9': 0, '10': 'name', '17': true},
    {
      '1': 'avatar_url',
      '3': 3,
      '4': 1,
      '5': 9,
      '9': 1,
      '10': 'avatarUrl',
      '17': true
    },
    {'1': 'edited_at_ms', '3': 4, '4': 1, '5': 4, '10': 'editedAtMs'},
  ],
  '8': [
    {'1': '_name'},
    {'1': '_avatar_url'},
  ],
};

/// Descriptor for `ChannelEdited`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List channelEditedDescriptor = $convert.base64Decode(
    'Cg1DaGFubmVsRWRpdGVkEh0KCmNoYW5uZWxfaWQYASABKAlSCWNoYW5uZWxJZBIXCgRuYW1lGA'
    'IgASgJSABSBG5hbWWIAQESIgoKYXZhdGFyX3VybBgDIAEoCUgBUglhdmF0YXJVcmyIAQESIAoM'
    'ZWRpdGVkX2F0X21zGAQgASgEUgplZGl0ZWRBdE1zQgcKBV9uYW1lQg0KC19hdmF0YXJfdXJs');

@$core.Deprecated('Use channelDeletedDescriptor instead')
const ChannelDeleted$json = {
  '1': 'ChannelDeleted',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'deleted_at_ms', '3': 2, '4': 1, '5': 4, '10': 'deletedAtMs'},
  ],
};

/// Descriptor for `ChannelDeleted`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List channelDeletedDescriptor = $convert.base64Decode(
    'Cg5DaGFubmVsRGVsZXRlZBIdCgpjaGFubmVsX2lkGAEgASgJUgljaGFubmVsSWQSIgoNZGVsZX'
    'RlZF9hdF9tcxgCIAEoBFILZGVsZXRlZEF0TXM=');

@$core.Deprecated('Use profileEditedDescriptor instead')
const ProfileEdited$json = {
  '1': 'ProfileEdited',
  '2': [
    {'1': 'user_id', '3': 1, '4': 1, '5': 9, '10': 'userId'},
    {
      '1': 'display_name',
      '3': 2,
      '4': 1,
      '5': 9,
      '9': 0,
      '10': 'displayName',
      '17': true
    },
    {
      '1': 'avatar_url',
      '3': 3,
      '4': 1,
      '5': 9,
      '9': 1,
      '10': 'avatarUrl',
      '17': true
    },
    {
      '1': 'status_text',
      '3': 4,
      '4': 1,
      '5': 9,
      '9': 2,
      '10': 'statusText',
      '17': true
    },
    {'1': 'edited_at_ms', '3': 5, '4': 1, '5': 4, '10': 'editedAtMs'},
  ],
  '8': [
    {'1': '_display_name'},
    {'1': '_avatar_url'},
    {'1': '_status_text'},
  ],
};

/// Descriptor for `ProfileEdited`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List profileEditedDescriptor = $convert.base64Decode(
    'Cg1Qcm9maWxlRWRpdGVkEhcKB3VzZXJfaWQYASABKAlSBnVzZXJJZBImCgxkaXNwbGF5X25hbW'
    'UYAiABKAlIAFILZGlzcGxheU5hbWWIAQESIgoKYXZhdGFyX3VybBgDIAEoCUgBUglhdmF0YXJV'
    'cmyIAQESJAoLc3RhdHVzX3RleHQYBCABKAlIAlIKc3RhdHVzVGV4dIgBARIgCgxlZGl0ZWRfYX'
    'RfbXMYBSABKARSCmVkaXRlZEF0TXNCDwoNX2Rpc3BsYXlfbmFtZUINCgtfYXZhdGFyX3VybEIO'
    'Cgxfc3RhdHVzX3RleHQ=');

@$core.Deprecated('Use usernameChangedDescriptor instead')
const UsernameChanged$json = {
  '1': 'UsernameChanged',
  '2': [
    {'1': 'user_id', '3': 1, '4': 1, '5': 9, '10': 'userId'},
    {'1': 'new_username', '3': 2, '4': 1, '5': 9, '10': 'newUsername'},
    {'1': 'changed_at_ms', '3': 3, '4': 1, '5': 4, '10': 'changedAtMs'},
  ],
};

/// Descriptor for `UsernameChanged`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List usernameChangedDescriptor = $convert.base64Decode(
    'Cg9Vc2VybmFtZUNoYW5nZWQSFwoHdXNlcl9pZBgBIAEoCVIGdXNlcklkEiEKDG5ld191c2Vybm'
    'FtZRgCIAEoCVILbmV3VXNlcm5hbWUSIgoNY2hhbmdlZF9hdF9tcxgDIAEoBFILY2hhbmdlZEF0'
    'TXM=');

@$core.Deprecated('Use typingDescriptor instead')
const Typing$json = {
  '1': 'Typing',
  '2': [
    {'1': 'is_typing', '3': 1, '4': 1, '5': 8, '10': 'isTyping'},
  ],
};

/// Descriptor for `Typing`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List typingDescriptor = $convert
    .base64Decode('CgZUeXBpbmcSGwoJaXNfdHlwaW5nGAEgASgIUghpc1R5cGluZw==');

@$core.Deprecated('Use messageStateChangedDescriptor instead')
const MessageStateChanged$json = {
  '1': 'MessageStateChanged',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'message_id', '3': 2, '4': 1, '5': 9, '10': 'messageId'},
    {
      '1': 'new_state',
      '3': 3,
      '4': 1,
      '5': 14,
      '6': '.vartalap.v3.payload.MessageStateValue',
      '10': 'newState'
    },
    {'1': 'changed_at_ms', '3': 4, '4': 1, '5': 4, '10': 'changedAtMs'},
    {'1': 'recipient_user_id', '3': 5, '4': 1, '5': 9, '10': 'recipientUserId'},
  ],
};

/// Descriptor for `MessageStateChanged`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List messageStateChangedDescriptor = $convert.base64Decode(
    'ChNNZXNzYWdlU3RhdGVDaGFuZ2VkEh0KCmNoYW5uZWxfaWQYASABKAlSCWNoYW5uZWxJZBIdCg'
    'ptZXNzYWdlX2lkGAIgASgJUgltZXNzYWdlSWQSQwoJbmV3X3N0YXRlGAMgASgOMiYudmFydGFs'
    'YXAudjMucGF5bG9hZC5NZXNzYWdlU3RhdGVWYWx1ZVIIbmV3U3RhdGUSIgoNY2hhbmdlZF9hdF'
    '9tcxgEIAEoBFILY2hhbmdlZEF0TXMSKgoRcmVjaXBpZW50X3VzZXJfaWQYBSABKAlSD3JlY2lw'
    'aWVudFVzZXJJZA==');

@$core.Deprecated('Use presenceDescriptor instead')
const Presence$json = {
  '1': 'Presence',
  '2': [
    {'1': 'user_id', '3': 1, '4': 1, '5': 9, '10': 'userId'},
    {'1': 'online', '3': 2, '4': 1, '5': 8, '10': 'online'},
    {'1': 'last_seen_ms', '3': 3, '4': 1, '5': 4, '10': 'lastSeenMs'},
  ],
};

/// Descriptor for `Presence`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List presenceDescriptor = $convert.base64Decode(
    'CghQcmVzZW5jZRIXCgd1c2VyX2lkGAEgASgJUgZ1c2VySWQSFgoGb25saW5lGAIgASgIUgZvbm'
    'xpbmUSIAoMbGFzdF9zZWVuX21zGAMgASgEUgpsYXN0U2Vlbk1z');

@$core.Deprecated('Use inviteSentDescriptor instead')
const InviteSent$json = {
  '1': 'InviteSent',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'users', '3': 2, '4': 3, '5': 9, '10': 'users'},
    {'1': 'name', '3': 3, '4': 1, '5': 9, '10': 'name'},
    {'1': 'at_ms', '3': 4, '4': 1, '5': 4, '10': 'atMs'},
  ],
};

/// Descriptor for `InviteSent`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List inviteSentDescriptor = $convert.base64Decode(
    'CgpJbnZpdGVTZW50Eh0KCmNoYW5uZWxfaWQYASABKAlSCWNoYW5uZWxJZBIUCgV1c2VycxgCIA'
    'MoCVIFdXNlcnMSEgoEbmFtZRgDIAEoCVIEbmFtZRITCgVhdF9tcxgEIAEoBFIEYXRNcw==');

@$core.Deprecated('Use inviteAnsweredDescriptor instead')
const InviteAnswered$json = {
  '1': 'InviteAnswered',
  '2': [
    {'1': 'channel_id', '3': 1, '4': 1, '5': 9, '10': 'channelId'},
    {'1': 'user', '3': 2, '4': 1, '5': 9, '10': 'user'},
    {
      '1': 'answer',
      '3': 3,
      '4': 1,
      '5': 14,
      '6': '.vartalap.v3.payload.InviteAnswer',
      '10': 'answer'
    },
    {'1': 'at_ms', '3': 4, '4': 1, '5': 4, '10': 'atMs'},
  ],
};

/// Descriptor for `InviteAnswered`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List inviteAnsweredDescriptor = $convert.base64Decode(
    'Cg5JbnZpdGVBbnN3ZXJlZBIdCgpjaGFubmVsX2lkGAEgASgJUgljaGFubmVsSWQSEgoEdXNlch'
    'gCIAEoCVIEdXNlchI5CgZhbnN3ZXIYAyABKA4yIS52YXJ0YWxhcC52My5wYXlsb2FkLkludml0'
    'ZUFuc3dlclIGYW5zd2VyEhMKBWF0X21zGAQgASgEUgRhdE1z');

@$core.Deprecated('Use contactJoinedDescriptor instead')
const ContactJoined$json = {
  '1': 'ContactJoined',
  '2': [
    {'1': 'user_id', '3': 1, '4': 1, '5': 9, '10': 'userId'},
  ],
};

/// Descriptor for `ContactJoined`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List contactJoinedDescriptor = $convert
    .base64Decode('Cg1Db250YWN0Sm9pbmVkEhcKB3VzZXJfaWQYASABKAlSBnVzZXJJZA==');
