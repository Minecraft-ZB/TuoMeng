export type ProtocolErrorCode =
  | 'INVALID_INPUT'
  | 'UNAUTHORIZED'
  | 'CREATE_SECRET_REQUIRED'
  | 'FORBIDDEN_HOST_ONLY'
  | 'ROOM_LOCKED'
  | 'VOICE_REPLACED'
  | 'PARTICIPANT_KICKED'
  | 'ROOM_NOT_FOUND'
  | 'INVITE_INVALID_OR_REVOKED'
  | 'ROOM_FULL'
  | 'RATE_LIMITED'
  | 'LIVEKIT_UNAVAILABLE'
  | 'INTERNAL_ERROR'
  | 'UPDATE_NOT_FOUND'
  | 'UPDATE_FILE_NOT_FOUND';

export interface ErrorEnvelope {
  error: {
    code: ProtocolErrorCode;
    message: string;
    retryable: boolean;
  };
}

export class AppError extends Error {
  public readonly statusCode: number;
  public readonly code: ProtocolErrorCode;
  public readonly retryable: boolean;
  public readonly headers?: Record<string, string>;

  constructor(
    statusCode: number,
    code: ProtocolErrorCode,
    message: string,
    retryable = false,
    headers?: Record<string, string>,
  ) {
    super(message);
    this.name = 'AppError';
    this.statusCode = statusCode;
    this.code = code;
    this.retryable = retryable;
    this.headers = headers;
  }

  public toEnvelope(): ErrorEnvelope {
    return {
      error: {
        code: this.code,
        message: this.message,
        retryable: this.retryable,
      },
    };
  }
}

export function isAppError(err: unknown): err is AppError {
  return err instanceof AppError;
}

export const Errors = {
  invalidInput(message: string): AppError {
    return new AppError(400, 'INVALID_INPUT', message, false);
  },
  unauthorized(message = '会话凭证无效或已过期'): AppError {
    return new AppError(401, 'UNAUTHORIZED', message, false);
  },
  createSecretRequired(message = '创建房间需要有效的建房密钥'): AppError {
    return new AppError(403, 'CREATE_SECRET_REQUIRED', message, false);
  },
  forbiddenHostOnly(message = '仅房主可执行此操作'): AppError {
    return new AppError(403, 'FORBIDDEN_HOST_ONLY', message, false);
  },
  roomLocked(message = '房间已锁定，暂不允许新成员加入'): AppError {
    return new AppError(403, 'ROOM_LOCKED', message, false);
  },
  voiceReplaced(): AppError {
    return new AppError(409, 'VOICE_REPLACED', '你的账号已在另一台设备加入语音，此设备已退出通话。', false);
  },
  participantKicked(message = '你已被房主移出该房间，无法重新加入'): AppError {
    return new AppError(403, 'PARTICIPANT_KICKED', message, false);
  },
  roomNotFound(message = '房间不存在或已关闭'): AppError {
    return new AppError(404, 'ROOM_NOT_FOUND', message, false);
  },
  inviteInvalidOrRevoked(message = '邀请码无效或已被房主撤销'): AppError {
    return new AppError(404, 'INVITE_INVALID_OR_REVOKED', message, false);
  },
  roomFull(message = '房间人数已达上限'): AppError {
    return new AppError(409, 'ROOM_FULL', message, false);
  },
  rateLimited(retryAfterSeconds: number): AppError {
    return new AppError(
      429,
      'RATE_LIMITED',
      '尝试过于频繁，请稍后再试',
      true,
      { 'Retry-After': String(Math.max(1, Math.ceil(retryAfterSeconds))) },
    );
  },
  livekitUnavailable(message = '语音媒体服务暂不可用，请稍后重试'): AppError {
    return new AppError(503, 'LIVEKIT_UNAVAILABLE', message, true);
  },
  internalError(message = '服务内部错误，请稍后重试'): AppError {
    return new AppError(500, 'INTERNAL_ERROR', message, true);
  },
  updateNotFound(message = '未找到对应渠道的更新清单'): AppError {
    return new AppError(404, 'UPDATE_NOT_FOUND', message, false);
  },
  updateFileNotFound(message = '未找到指定的更新安装包'): AppError {
    return new AppError(404, 'UPDATE_FILE_NOT_FOUND', message, false);
  },
};
