/**
 * Native PTY module (libentry.so) type declarations.
 */

/**
 * Creates a PTY session, forks a shell attached to it and starts reading.
 *
 * @param id - unique session identifier
 * @param onData - called with UTF-8 safe chunks of terminal output
 * @param onExit - called once with the normalized exit code
 *   (WEXITSTATUS, or 128+signal for killed processes)
 * @returns true if the PTY was created successfully
 */
export const createPty: (id: string, onData: (data: string) => void,
  onExit: (code: number) => void) => boolean;

/**
 * Writes data to the PTY master fd of the given session.
 */
export const ptyWrite: (id: string, data: string) => void;

/**
 * Resizes the pseudo terminal (TIOCSWINSZ).
 */
export const ptyResize: (id: string, rows: number, cols: number) => void;

/**
 * Kills the shell process (SIGKILL), closes the master fd and cleans up.
 */
export const ptyKill: (id: string) => void;

/**
 * Returns the reason of the most recent createPty failure
 * (e.g. "fork:errno=11"), or an empty string if none recorded.
 */
export const lastError: () => string;

/**
 * Returns the native build version through a function ("3" for the latest).
 */
export const version: () => string;

/**
 * Native build version stamp ("3" for the latest). Absent on stale libs.
 */
export const ptyVersion: string;
