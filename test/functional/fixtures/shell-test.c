#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#ifdef MSWIN
# include <windows.h>
# define usleep(usecs) Sleep((usecs) / 1000)
#else
# include <stdlib.h>
# include <termios.h>
# include <unistd.h>
extern char **environ;
#endif

static void flush_wait(void)
{
  fflush(NULL);
  usleep(10 * 1000);  // Wait 10 ms.
}

static void help(void)
{
  puts("Fake shell");
  puts("");
  puts("Usage:");
  puts("  shell-test --help");
  puts("    Prints this help to stdout.");
  puts("  shell-test");
  puts("  shell-test EXE");
  puts("    Prints \"ready $ \" to stderr.");
  puts("  shell-test -t {prompt text}");
  puts("    Prints \"{prompt text} $ \" to stderr.");
  puts("  shell-test EXE \"prog args...\"");
  puts("    Prints \"ready $ prog args...\\n\" to stderr.");
  puts("  shell-test -t {prompt text} EXE \"prog args...\"");
  puts("    Prints \"{prompt text} $ progs args...\" to stderr.");
  puts("  shell-test EXECVE [key=value] ... -- \"prog\" \"arg0\" args...");
  puts("    Executes prog with command line arg0 args... using execve().");
  puts("    Each key=value pair passed is added to environ[] without deduplicating.");
  puts("  shell-test REP N {text}");
  puts("    Prints \"{lnr}: {text}\\n\" to stdout N times, pausing every 100 lines.");
  puts("    Example:");
  puts("      shell-test REP 97 \"foo bar\"");
  puts("      0: foo bar");
  puts("      ...");
  puts("      96: foo bar");
  puts("  shell-test REPFAST N {text}");
  puts("    Like REP, but print as fast as possible and then exit immediately.");
  puts("  shell-test INTERACT");
  puts("    Prints \"interact $ \" to stderr, and waits for \"exit\" input.");
  puts("  shell-test HOLD");
  puts("    Prints \"holding $ \" to stderr, and waits indefinitely (without reading stdin, unlike INTERACT).");
  puts("  shell-test EXIT {code}");
  puts("    Exits immediately with exit code \"{code}\".");
}

#ifndef MSWIN
static void drain_tty(void) {
  // Sometimes the final output to TTY can be lost (at least on FreeBSD).
  // Call tcdrain() to ensure all output has been transmitted to host terminal.
  tcdrain(STDOUT_FILENO);
  tcdrain(STDERR_FILENO);
}
#endif

int main(int argc, char **argv)
{
#ifdef MSWIN
  SetConsoleOutputCP(CP_UTF8);
#else
  atexit(drain_tty);
#endif

  if (argc == 2 && strcmp(argv[1], "--help") == 0) {
    help();
  }

  if (argc >= 2) {
    if (strcmp(argv[1], "-t") == 0) {
      if (argc < 3) {
        fprintf(stderr, "Missing prompt text for -t option\n");
        return 5;
      } else {
        fprintf(stderr, "%s $ ", argv[2]);
        if (argc >= 5 && (strcmp(argv[3], "EXE") == 0)) {
          fprintf(stderr, "%s\n", argv[4]);
        }
      }
    } else if (strcmp(argv[1], "EXE") == 0) {
      if (argc >= 3) {
        fprintf(stderr, "ready $ %s\n", argv[2]);
      } else {
        fprintf(stderr, "ready $ ");
      }
#ifndef MSWIN
    } else if (strcmp(argv[1], "EXECVE") == 0) {
      int exec_index = 2;
      while (exec_index < argc && strcmp(argv[exec_index], "--") != 0) {
        if (strchr(argv[exec_index], '=') == NULL) {
          fprintf(stderr, "EXECVE environment entry must contain '=': %s\n",
                  argv[exec_index]);
          return 6;
        }
        exec_index++;
      }
      if (exec_index == argc) {
        fprintf(stderr, "EXECVE missing -- separator\n");
        return 6;
      }
      if (exec_index + 2 >= argc) {
        fprintf(stderr, "EXECVE expects \"prog\" and \"arg0\"\n");
        return 6;
      }

      int environ_count = 0;
      for (char **env = environ; *env != NULL; env++) {
        environ_count++;
      }
      int env_count = environ_count + exec_index - 2;
      char **envp = malloc((size_t)(env_count + 1) * sizeof(*envp));
      if (envp == NULL) {
        fprintf(stderr, "EXECVE: out of memory\n");
        return 6;
      }

      int env_index = 0;
      for (char **env = environ; *env != NULL; env++) {
        envp[env_index++] = *env;
      }
      for (int i = 2; i < exec_index; i++) {
        envp[env_index++] = argv[i];
      }
      envp[env_index] = NULL;

      execve(argv[exec_index + 1], argv + exec_index + 2, envp);
      perror("execve");
      free(envp);
      return 6;
#endif
    } else if (strcmp(argv[1], "REP") == 0 || strcmp(argv[1], "REPFAST") == 0) {
      bool fast = strcmp(argv[1], "REPFAST") == 0;
      if (argc != 4) {
        fprintf(stderr, "REP/REPFAST expects exactly 3 arguments\n");
        return 4;
      }
      int count = 0;
      if (sscanf(argv[2], "%d", &count) != 1) {
        fprintf(stderr, "Invalid count: %s\n", argv[2]);
        return 4;
      }
      for (int i = 0; i < count; i++) {
        printf("%d: %s\n", i, argv[3]);
        if (!fast && i % 100 == 0) {
          usleep(1000);  // Wait 1 ms (simulate typical output).
        }
        fflush(NULL);
      }
    } else if (strcmp(argv[1], "UTF-8") == 0) {
      // test split-up UTF-8 sequence
      printf("\xc3"); flush_wait();
      printf("\xa5\n"); flush_wait();

      // split up a 2+2 grapheme clusters all possible ways
      printf("ref: \xc3\xa5\xcc\xb2\n"); flush_wait();

      printf("1: \xc3"); flush_wait();
      printf("\xa5\xcc\xb2\n"); flush_wait();

      printf("2: \xc3\xa5"); flush_wait();
      printf("\xcc\xb2\n"); flush_wait();

      printf("3: \xc3\xa5\xcc"); flush_wait();
      printf("\xb2\n"); flush_wait();
    } else if (strcmp(argv[1], "INTERACT") == 0) {
      char input[256];
      char cmd[100];
      int arg;

      while (true) {
        fprintf(stderr, "interact $ ");

        if (fgets(input, sizeof(input), stdin) == NULL) {
          break;  // EOF
        }

        if (1 == sscanf(input, "%99s %d", cmd, &arg)) {
          arg = 0;
        }
        if (strcmp(cmd, "exit") == 0) {
          return arg;
        } else {
          fprintf(stderr, "command not found: %s\n", cmd);
        }
      }
    } else if (strcmp(argv[1], "HOLD") == 0) {
      fprintf(stderr, "holding $ ");
      fflush(NULL);
      while (true) {
#ifdef MSWIN
        Sleep(1000);
#else
        pause();
#endif
      }
    } else if (strcmp(argv[1], "EXIT") == 0) {
      int code = 1;
      if (argc >= 3) {
        if (sscanf(argv[2], "%d", &code) != 1) {
          fprintf(stderr, "Invalid exit code: %s\n", argv[2]);
          return 2;
        }
      }
      return code;
    } else {
      fprintf(stderr, "Unknown first argument: %s\n", argv[1]);
      return 3;
    }
    fflush(NULL);
    return 0;
  } else if (argc == 1) {
    fprintf(stderr, "ready $ ");
    return 0;
  } else {
    fprintf(stderr, "Missing first argument\n");
    return 2;
  }
}
