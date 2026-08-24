import { TerminalLine, TerminalSession, TerminalSessionStatus } from '../models/TerminalModels';

export interface TerminalBackend {
  listSessions(): TerminalSession[];
  /** @returns 是否命中会话并写入（false = 会话不存在或命令为空） */
  write(sessionId: string, command: string): boolean;
  createSession(): TerminalSession;
  closeSession(sessionId: string): void;
}

export class InMemoryTerminalBackend implements TerminalBackend {
  private sessionCounter: number = 0;

  private sessions: TerminalSession[] = [
    new TerminalSession('local-1', 'zsh · local', 'zsh', '~/workspace', [
      new TerminalLine('hmWaveTerminal  /  local shell'),
      new TerminalLine('Connected to development workspace'),
      new TerminalLine('Last login: today on ttys001'),
      new TerminalLine(''),
      new TerminalLine('Ready for input.', 'muted')
    ]),
    new TerminalSession('build-1', 'build · local', 'zsh', '~/workspace', [
      new TerminalLine('Build monitor'),
      new TerminalLine('Waiting for a build command...', 'muted')
    ]),
    new TerminalSession('logs-1', 'logs · local', 'zsh', '~/workspace', [
      new TerminalLine('Log stream'),
      new TerminalLine('[system] workspace opened', 'muted'),
      new TerminalLine('[system] no new events', 'muted')
    ]),
    new TerminalSession('remote-1', 'remote · ssh', 'ssh', 'devbox', [
      new TerminalLine('SSH backend placeholder'),
      new TerminalLine('Native PTY / SSH can be attached here.', 'muted')
    ])
  ];

  listSessions(): TerminalSession[] {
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

  write(sessionId: string, command: string): boolean {
    let session: TerminalSession | undefined = this.sessions.find((item: TerminalSession): boolean => item.id === sessionId);
    if (session === undefined || command.trim().length === 0) {
      return false;
    }
    let normalized: string = command.trim();
    session.lines.push(new TerminalLine('$ ' + command, 'command'));
    if (normalized === 'clear') {
      session.lines = [];
    } else if (normalized === 'pwd') {
      session.lines.push(new TerminalLine(session.location));
    } else if (normalized === 'help') {
      session.lines.push(new TerminalLine('built-in: pwd, ls, echo <text>, whoami, uname, clear, help'));
      session.lines.push(new TerminalLine('native PTY unavailable: arbitrary shell commands are disabled', 'muted'));
    } else if (normalized === 'ls') {
      session.lines.push(new TerminalLine('workspace/'));
      session.lines.push(new TerminalLine('entry/'));
      session.lines.push(new TerminalLine('build-profile.json5'));
    } else if (normalized === 'whoami') {
      session.lines.push(new TerminalLine('app-sandbox'));
    } else if (normalized === 'uname') {
      session.lines.push(new TerminalLine('HarmonyOS app sandbox'));
    } else if (normalized.indexOf('echo ') === 0) {
      session.lines.push(new TerminalLine(normalized.substring(5)));
    } else {
      session.lines.push(new TerminalLine('command not found: ' + normalized, 'muted'));
      session.lines.push(new TerminalLine('native PTY unavailable; command was not executed', 'muted'));
    }
    session.status = TerminalSessionStatus.ACTIVE;
    return true;
  }

  closeSession(sessionId: string): void {
    this.sessions = this.sessions.filter((item: TerminalSession): boolean => item.id !== sessionId);
  }

  createSession(): TerminalSession {
    this.sessionCounter += 1;
    let session: TerminalSession = new TerminalSession(
      // 独立前缀，避免与预置的 local-1 冲突导致 ForEach key 重复
      'session-' + this.sessionCounter.toString(),
      'shell · local',
      'zsh',
      '~/workspace',
      [new TerminalLine('New local session'), new TerminalLine('Mock backend ready.', 'muted')]
    );
    this.sessions.push(session);
    return this.snapshot(session);
  }
}
