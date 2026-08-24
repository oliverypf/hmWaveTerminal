import { TerminalLine, TerminalSession, TerminalSessionStatus } from '../models/TerminalModels';
import { InMemoryTerminalBackend } from './TerminalSessionService';

const TAG: string = 'PtyTerminalBackend';
const LOAD_TIMEOUT_MS: number = 3000;

/**
 * libentry.so 的 native 契约（由并行 worker 实现）。
 * 通过懒加载动态 import 获取，避免静态 import 在模块加载期抛异常导致整页白屏。
 */
interface NativePty {
  createPty(id: string, onData: (data: string) => void, onExit: (code: number) => void): boolean;
  ptyWrite(id: string, data: string): void;
  ptyResize(id: string, rows: number, cols: number): void;
  ptyKill(id: string): void;
  /** 最近一次 createPty 失败的原因（如 "fork:errno=11"），无记录返回空串 */
  lastError(): string;
  /** native 版本函数（最新构建返回 "3"）；旧 .so 无此函数 */
  version(): string;
  /** 兼容旧版本的 value 版本戳 */
  ptyVersion: string;
}

/**
 * 真实 PTY 终端后端。
 *
 * 懒加载策略：首次使用时才 await import('libentry.so')，失败或超时则
 * enterDegraded('load')，之后所有请求走 InMemoryTerminalBackend mock，保证不崩、不白屏。
 * 注：createSession/write/closeSession 为 async（动态 import 是异步的），
 * 结构上兼容 UI 用法，但不再声明 implements TerminalBackend（同步签名）。
 */
export class PtyTerminalBackend {
  private sessionCounter: number = 0;
  private sessions: TerminalSession[] = [];
  // 每个会话的未换行尾行暂存区，等待下一个数据块拼接
  private pendingBuffers: Map<string, string> = new Map<string, string>();
  // 降级标记：native 侧不可用时为 true，此后全部走 mock 后端
  private degraded: boolean = false;
  // 降级原因（load/createPty/ptyWrite/unexpected），独立保存避免被后续事件覆盖
  private degradedReason: string = '';
  // 懒加载状态缓存
  private nativePty: NativePty | undefined = undefined;
  private loadAttempted: boolean = false;
  private fallback: InMemoryTerminalBackend = new InMemoryTerminalBackend();
  private listeners: Array<() => void> = [];
  // 最近一次关键事件（供屏幕诊断条展示）
  private lastEvent: string = 'init';

  /** 注册会话变化回调（供页面刷新），返回取消注册函数 */
  onSessionsChanged(callback: () => void): () => void {
    this.listeners.push(callback);
    let listeners = this.listeners;
    return (): void => {
      let idx = listeners.indexOf(callback);
      if (idx >= 0) {
        listeners.splice(idx, 1);
      }
    };
  }

  /**
   * 懒加载 libentry.so：仅尝试一次，成功缓存到 nativePty；
   * 抛异常 / 加载超时均进入降级模式并返回 undefined。绝不向外抛错。
   */
  private async loadPty(): Promise<NativePty | undefined> {
    if (this.loadAttempted) {
      return this.nativePty;
    }
    this.loadAttempted = true;
    try {
      let importPromise: Promise<object> = import('libentry.so') as Promise<object>;
      // 加载超时保护：3s 内未完成视为设备不支持
      let timer: Promise<NativePty | undefined> = new Promise<NativePty | undefined>(
        (resolve: (value: NativePty | undefined) => void): void => {
          setTimeout((): void => {
            resolve(undefined);
          }, LOAD_TIMEOUT_MS);
        });
      let raced: object | undefined = await Promise.race([importPromise, timer]) as object | undefined;
      if (raced === undefined) {
        throw new Error('load libentry.so timed out');
      }
      let mod: NativePty = raced as NativePty;
      this.nativePty = mod;
      this.markEvent('loaded');
      console.info(TAG + ' libentry.so loaded');
      return mod;
    } catch (err) {
      console.error(TAG + ' loadPty failed: ' + JSON.stringify(err));
      this.nativePty = undefined;
      this.enterDegraded('load');
      return undefined;
    }
  }

  listSessions(): TerminalSession[] {
    if (this.degraded) {
      return this.fallback.listSessions();
    }
    let snapshots: TerminalSession[] = [];
    this.sessions.forEach((session: TerminalSession): void => {
      snapshots.push(this.snapshot(session));
    });
    return snapshots;
  }

  private snapshot(session: TerminalSession): TerminalSession {
    let lines: TerminalLine[] = [];
    session.lines.forEach((line: TerminalLine): void => {
      lines.push(new TerminalLine(line.text, line.tone));
    });
    return new TerminalSession(session.id, session.title, session.shell, session.location, lines);
  }

  async createSession(): Promise<TerminalSession> {
    try {
      let ptyMod: NativePty | undefined = undefined;
      if (!this.degraded) {
        ptyMod = await this.loadPty();
      }
      if (this.degraded || ptyMod === undefined) {
        let mock = this.fallback.createSession();
        this.notifyChanged();
        return mock;
      }
      this.sessionCounter += 1;
      let id: string = 'session-' + this.sessionCounter.toString();
      let session: TerminalSession = new TerminalSession(
        id,
        'shell · local',
        'zsh',
        '~/workspace',
        [new TerminalLine('Connecting to local shell...', 'muted')]
      );
      let ok: boolean = false;
      try {
        // 匿名回调显式参数类型；闭包捕获当前会话 id
        let sid: string = id;
        ok = ptyMod.createPty(sid, (data: string): void => {
          this.handleOutput(sid, data);
        }, (code: number): void => {
          this.handleExit(sid, code);
        });
      } catch (err) {
        console.error(TAG + ' createPty threw: ' + JSON.stringify(err));
        ok = false;
      }
      console.info(TAG + ' createPty(' + id + ') returned ' + ok.toString());
      if (!ok) {
        // native 不支持 / 创建失败：进入降级模式并转交 mock 后端
        let detail: string = '';
        try {
          detail = ptyMod.lastError();
        } catch (err) {
          console.error(TAG + ' lastError() threw: ' + JSON.stringify(err));
        }
        console.warn(TAG + ' native PTY unavailable (' + detail + '), falling back to in-memory backend');
        this.enterDegraded('createPty' + (detail.length > 0 ? ':' + detail : ''));
        let mock = this.fallback.createSession();
        this.notifyChanged();
        return mock;
      }
      this.sessions.push(session);
      this.pendingBuffers.set(id, '');
      this.markEvent('created:' + id);
      this.notifyChanged();
      return this.snapshot(session);
    } catch (err) {
      // 兜底：任何异常都不冒泡到 UI 层
      console.error(TAG + ' createSession unexpected error: ' + JSON.stringify(err));
      this.enterDegraded('unexpected');
      let mock = this.fallback.createSession();
      this.notifyChanged();
      return mock;
    }
  }

  async write(sessionId: string, command: string): Promise<void> {
    try {
      if (command.trim().length === 0) {
        return;
      }
      let ptyMod: NativePty | undefined = undefined;
      if (!this.degraded) {
        ptyMod = await this.loadPty();
      }
      if (this.degraded || ptyMod === undefined) {
        let delivered: boolean = this.fallback.write(sessionId, command);
        if (delivered) {
          this.markEvent('write mock');
        } else {
          // mock 内找不到该会话：此前是静默丢弃，导致"输入无反应"且行数不变
          this.markEvent('write MISS sid=' + sessionId);
          console.warn(TAG + ' write(mock) MISS: session not found sid=' + sessionId);
        }
        console.info(TAG + ' write(mock) sid=' + sessionId + ' cmd=' + command + ' delivered=' + delivered.toString());
        this.notifyChanged();
        return;
      }
      let session: TerminalSession | undefined =
        this.sessions.find((item: TerminalSession): boolean => item.id === sessionId);
      if (session === undefined) {
        this.markEvent('write:no session');
        console.warn(TAG + ' write target not found: ' + sessionId);
        return;
      }
      // 命令回显行（command tone）由本层负责，native 只收到带换行的完整命令
      session.lines.push(new TerminalLine('$ ' + command, 'command'));
      session.status = TerminalSessionStatus.ACTIVE;
      try {
        ptyMod.ptyWrite(sessionId, command + '\n');
        this.markEvent('write ok');
        console.info(TAG + ' ptyWrite ok sid=' + sessionId + ' bytes=' + (command.length + 1).toString());
      } catch (err) {
        console.error(TAG + ' ptyWrite failed: ' + JSON.stringify(err));
        this.enterDegraded('ptyWrite');
        session.lines.push(new TerminalLine('mock backend: command queued', 'muted'));
      }
    } catch (err) {
      console.error(TAG + ' write unexpected error: ' + JSON.stringify(err));
    }
    this.notifyChanged();
  }

  async closeSession(sessionId: string): Promise<void> {
    try {
      let ptyMod: NativePty | undefined = undefined;
      if (!this.degraded) {
        ptyMod = await this.loadPty();
      }
      if (!(this.degraded || ptyMod === undefined)) {
        let mod: NativePty = ptyMod;
        try {
          mod.ptyKill(sessionId);
        } catch (err) {
          console.error(TAG + ' ptyKill failed: ' + JSON.stringify(err));
        }
      }
      this.fallback.closeSession(sessionId);
      this.sessions = this.sessions.filter((item: TerminalSession): boolean => item.id !== sessionId);
      this.pendingBuffers.delete(sessionId);
    } catch (err) {
      console.error(TAG + ' closeSession unexpected error: ' + JSON.stringify(err));
    }
    this.notifyChanged();
  }

  resize(sessionId: string, rows: number, cols: number): void {
    if (this.degraded || this.nativePty === undefined) {
      return;
    }
    try {
      this.nativePty.ptyResize(sessionId, rows, cols);
    } catch (err) {
      console.error(TAG + ' ptyResize failed: ' + JSON.stringify(err));
    }
  }

  isDegraded(): boolean {
    return this.degraded;
  }

  /** native 模块是否已成功加载 */
  isLoaded(): boolean {
    return this.nativePty !== undefined;
  }

  /** 最近一次关键事件文本（诊断条用） */
  getLastEvent(): string {
    return this.lastEvent;
  }

  /** 降级原因（未降级返回空串），供诊断条持久展示 */
  getDegradedReason(): string {
    return this.degradedReason;
  }

  /** native 版本探测优先调用函数，避免 value export 在动态 import 中读取异常 */
  getNativeInfo(): string {
    if (this.nativePty === undefined) {
      return '-';
    }
    try {
      return this.nativePty.version();
    } catch (err) {
      try {
        let v: string = this.nativePty.ptyVersion;
        return v === undefined ? 'stale' : v;
      } catch (fallbackErr) {
        return 'stale';
      }
    }
  }

  private markEvent(event: string): void {
    this.lastEvent = event;
  }

  /**
   * 处理 native 输出块：
   * 1. 过滤 OSC 序列 \x1b]...\x07
   * 2. 剥离 CSI 转义序列 \x1b[...字母
   * 3. 过滤 \r
   * 4. 按 \n 切行追加到 session.lines，无换行尾行暂存到 pendingBuffer
   */
  private handleOutput(sessionId: string, data: string): void {
    try {
      if (data.length === 0) {
        return;
      }
      console.info(TAG + ' output chunk sid=' + sessionId + ' len=' + data.length.toString());
      this.markEvent('output+' + data.length.toString() + 'B');
      let session: TerminalSession | undefined =
        this.sessions.find((item: TerminalSession): boolean => item.id === sessionId);
      if (session === undefined) {
        return;
      }
      let cleaned: string = data
        .replace(/\x1b\][^\x07]*\x07/g, '')
        .replace(/\x1b\[[0-9;?]*[A-Za-z]/g, '')
        .replace(/\r/g, '');
      let pending: string | undefined = this.pendingBuffers.get(sessionId);
      if (pending === undefined) {
        pending = '';
      }
      let merged: string = pending + cleaned;
      let parts: string[] = merged.split('\n');
      // 最后一段是未以 \n 结尾的尾行，留待下一块拼接
      let remainder: string = parts[parts.length - 1];
      for (let i = 0; i < parts.length - 1; i++) {
        session.lines.push(new TerminalLine(parts[i]));
      }
      this.pendingBuffers.set(sessionId, remainder);
    } catch (err) {
      console.error(TAG + ' handleOutput error: ' + JSON.stringify(err));
    }
    this.notifyChanged();
  }

  private handleExit(sessionId: string, code: number): void {
    try {
      let session: TerminalSession | undefined =
        this.sessions.find((item: TerminalSession): boolean => item.id === sessionId);
      if (session !== undefined) {
        session.status = TerminalSessionStatus.IDLE;
        session.lines.push(new TerminalLine('[process exited with code ' + code.toString() + ']', 'muted'));
        this.markEvent('exit:' + code.toString());
      }
    } catch (err) {
      console.error(TAG + ' handleExit error: ' + JSON.stringify(err));
    }
    this.notifyChanged();
  }

  private enterDegraded(reason: string): void {
    if (this.degraded) {
      return;
    }
    console.warn(TAG + ' entering degraded mode due to: ' + reason);
    this.degraded = true;
    this.degradedReason = reason;
    this.lastEvent = 'degraded:' + reason;
  }

  private notifyChanged(): void {
    // 拷贝遍历，避免回调中注销自身导致遍历异常
    let listeners: Array<() => void> = this.listeners.slice();
    listeners.forEach((listener: () => void): void => {
      try {
        listener();
      } catch (err) {
        console.error(TAG + ' listener error: ' + JSON.stringify(err));
      }
    });
  }
}
