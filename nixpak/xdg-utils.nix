{ pkgs, ... }:

let
  # Hands the URI to xdg-desktop-portal, which opens it with the host's
  # default handler (outside the sandbox). Subscribes to Request.Response on
  # the same D-Bus connection before calling OpenURI and waits for Response so
  # disconnecting cannot cancel an interactive browser chooser.
  # URIs only — local files would need OpenFile, which takes an fd.
  # https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.OpenURI.html
  portalOpenUriSrc = pkgs.writeText "portal-xdg-open.c" ''
    #include <gio/gio.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>

    typedef struct {
      GMainLoop *loop;
      guint32 code;
      gboolean got_response;
    } State;

    static void on_response(
        GDBusConnection *conn, const gchar *sender, const gchar *obj_path,
        const gchar *iface, const gchar *sig, GVariant *params, gpointer user_data) {
      (void)conn;
      (void)sender;
      (void)obj_path;
      (void)iface;
      (void)sig;
      State *st = (State *)user_data;
      g_variant_get(params, "(u@a{sv})", &st->code, NULL);
      st->got_response = TRUE;
      g_main_loop_quit(st->loop);
    }

    static void on_closed(
        GDBusConnection *conn, gboolean remote_peer_vanished,
        GError *err, gpointer user_data) {
      (void)conn;
      (void)remote_peer_vanished;
      (void)err;
      State *st = (State *)user_data;
      g_main_loop_quit(st->loop);
    }

    int main(int argc, char **argv) {
      if (argc < 2 || argv[1][0] == '\0') {
        fprintf(stderr, "Usage: xdg-open <uri>\n");
        return 1;
      }

      GError *err = NULL;
      GDBusConnection *conn = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &err);
      if (!conn) {
        fprintf(stderr, "xdg-open: session bus error: %s\n", err ? err->message : "unknown");
        g_clear_error(&err);
        return 1;
      }

      const gchar *unique = g_dbus_connection_get_unique_name(conn);
      if (!unique || unique[0] != ':') {
        fprintf(stderr, "xdg-open: unexpected bus unique name\n");
        g_object_unref(conn);
        return 1;
      }

      gchar *sender_seg = g_strdup(unique + 1);
      for (gchar *p = sender_seg; *p; p++) {
        if (*p == '.') *p = '_';
      }
      gchar *token = g_strdup_printf("xdg_open_%ld_%u", (long)getpid(), g_random_int());
      gchar *req_path = g_strdup_printf(
          "/org/freedesktop/portal/desktop/request/%s/%s", sender_seg, token);

      State st = {
        .loop = g_main_loop_new(NULL, FALSE),
        .code = 2,
        .got_response = FALSE,
      };
      guint sub_id = g_dbus_connection_signal_subscribe(
          conn,
          "org.freedesktop.portal.Desktop",
          "org.freedesktop.portal.Request",
          "Response",
          req_path,
          NULL,
          G_DBUS_SIGNAL_FLAGS_NONE,
          on_response,
          &st,
          NULL);
      gulong closed_id = g_signal_connect(conn, "closed", G_CALLBACK(on_closed), &st);

      GVariantBuilder opts;
      g_variant_builder_init(&opts, G_VARIANT_TYPE_VARDICT);
      g_variant_builder_add(&opts, "{sv}", "handle_token", g_variant_new_string(token));

      GVariant *ret = g_dbus_connection_call_sync(
          conn,
          "org.freedesktop.portal.Desktop",
          "/org/freedesktop/portal/desktop",
          "org.freedesktop.portal.OpenURI",
          "OpenURI",
          g_variant_new("(ss@a{sv})", "", argv[1], g_variant_builder_end(&opts)),
          G_VARIANT_TYPE("(o)"),
          G_DBUS_CALL_FLAGS_NONE,
          -1,
          NULL,
          &err);

      guint fallback_sub_id = 0;
      if (!ret) {
        fprintf(stderr, "xdg-open: OpenURI failed: %s\n", err ? err->message : "unknown");
        g_clear_error(&err);
      } else {
        const gchar *actual_path = NULL;
        g_variant_get(ret, "(&o)", &actual_path);
        if (actual_path && strcmp(actual_path, req_path) != 0) {
          fallback_sub_id = g_dbus_connection_signal_subscribe(
              conn,
              "org.freedesktop.portal.Desktop",
              "org.freedesktop.portal.Request",
              "Response",
              actual_path,
              NULL,
              G_DBUS_SIGNAL_FLAGS_NONE,
              on_response,
              &st,
              NULL);
        }
        g_main_loop_run(st.loop);
        g_variant_unref(ret);
      }

      if (fallback_sub_id) {
        g_dbus_connection_signal_unsubscribe(conn, fallback_sub_id);
      }
      g_signal_handler_disconnect(conn, closed_id);
      g_dbus_connection_signal_unsubscribe(conn, sub_id);
      g_main_loop_unref(st.loop);
      g_free(req_path);
      g_free(token);
      g_free(sender_seg);
      g_object_unref(conn);

      return (st.got_response && st.code == 0) ? 0 : 1;
    }
  '';

  mkSandboxedXdgUtils =
    pkgs.runCommand "sandboxed-xdg-open"
      {
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.stdenv.cc
        ];
        buildInputs = [ pkgs.glib ];
      }
      ''
        mkdir -p $out/bin
        $CC -O2 -Wall -Wextra -Werror ${portalOpenUriSrc} \
          $(pkg-config --cflags --libs gio-2.0) \
          -o $out/bin/xdg-open
      '';
in
pkgs.symlinkJoin {
  name = "sandboxed-xdg-utils";
  paths = [
    mkSandboxedXdgUtils
    pkgs.xdg-utils
  ];
}
