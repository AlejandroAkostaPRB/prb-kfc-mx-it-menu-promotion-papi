import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.Objects;

class PromotionSqlTest {
    public static void main(String[] args) throws Exception {
        var url = args[0];
        if (!url.matches("jdbc:postgresql://127\\.0\\.0\\.1:[0-9]+/promotion_test")) {
            throw new IllegalArgumentException("Use a disposable local database named promotion_test");
        }
        String password = System.getenv("PGPASSWORD");
        if (args.length == 2 && args[1].equals("--create")) {
            String adminUrl = url.replace("/promotion_test", "/postgres");
            try (var admin = DriverManager.getConnection(adminUrl, "postgres", password)) {
                execute(admin, "CREATE DATABASE promotion_test");
            }
        }
        try (var first = DriverManager.getConnection(url, "postgres", password);
             var second = DriverManager.getConnection(url, "postgres", password)) {
            execute(first, Files.readString(Path.of("db/test/fixture.sql")));
            execute(first, Files.readString(Path.of("db/proposed/promotion.sql")));
            execute(first, """
                INSERT INTO menu_promotion.calendar(server_env,time_zone,opens_at,allowed_days)
                VALUES ('DEV','UTC','00:00',ARRAY[1,2,3,4,5,6,7]::smallint[]);
                """);
            String today = "(clock_timestamp() AT TIME ZONE 'UTC')::date";
            seed(first, 1, today + "+1");
            expect("SCHEDULED", schedule(first, 1, today + "+1"));
            first.setAutoCommit(false);
            expect("BEGIN:1", scalar(first, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect(null, scalar(second, "SELECT action FROM menu_promotion.claim('DEV',90)"));
            first.commit();
            first.setAutoCommit(true);
            expect("AUTHORIZED", begin(first, 1, 1));
            expect("false", scalar(second, "SELECT menu_promotion.cancel(" + release(1) + ",'test')::text"));

            // Emulate a restart after dispatch. The next worker may only consult YRG.
            expire(first, 1);
            expect("POLL:2", scalar(second, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("STALE", observe(first, 1, 1, "ACCEPTED"));
            expect("RECONCILE", observe(second, 1, 2, "UNCONFIRMED"));
            due(first, 1);
            expect("POLL:3", scalar(first, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("MERGE_CONFIRMED", observe(first, 1, 3, "CONFIRMED"));
            expect("1", scalar(first, "SELECT count(*) FROM menu_promotion.step WHERE state='CONFIRMED' AND step='11'"));
            expect("6", scalar(first, "SELECT count(*) FROM menu_promotion.step WHERE state='PENDING_INTEGRATION'"));
            expect("ALREADY_STARTED", schedule(first, 1, today + "+1"));

            seed(first, 2, "DATE '2030-12-25'");
            expect("WAITING_CALENDAR", schedule(first, 2, "DATE '2030-12-25'"));
            seed(first, 3, today + "+1");
            expect("SCHEDULED", schedule(first, 3, today + "+1"));
            expect("BEGIN:1", scalar(first, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("true", scalar(second, "SELECT menu_promotion.cancel(" + release(3) + ",'test')::text"));
            expect("STALE", begin(first, 3, 1));
            seed(first, 4, today + "+1");
            expect("SCHEDULED", schedule(first, 4, today + "+1"));
            expect("BEGIN:1", scalar(first, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            execute(second, "UPDATE menu_promotion.eligibility SET certification_current=false WHERE release_id=" + release(4));
            expect("ON_HOLD", begin(first, 4, 1));

            seed(first, 5, today + "+1");
            expect("SCHEDULED", schedule(first, 5, today + "+1"));
            expect("BEGIN:1", scalar(first, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("AUTHORIZED", begin(first, 5, 1));
            expect("RECONCILE", observe(first, 5, 1, "DUPLICATE"));
            execute(first, "UPDATE menu_promotion.work SET deadline_at=clock_timestamp()-interval '1 second' WHERE release_id=" + release(5));
            due(first, 5);
            expect("POLL:2", scalar(second, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("ON_HOLD", observe(second, 5, 2, "UNCONFIRMED"));
            expect("true", scalar(first, "SELECT menu_promotion.resume_reconciliation(" + release(5) + ",'case-PRB',1800)::text"));
            expect("POLL:4", scalar(second, "SELECT action || ':' || fence FROM menu_promotion.claim('DEV',90)"));
            expect("POLLING", observe(second, 5, 4, "PENDING"));
            System.out.println("PostgreSQL: exclusive claim, calendar, cancellation, certification, restart, duplicate, deadline and merge confirmation passed.");
        }
    }

    private static void seed(Connection c, int id, String day) throws Exception {
        execute(c, "INSERT INTO business.rsp_releases VALUES (" + release(id) + ",'REL-" + id + "',89,1,false);"
            + "INSERT INTO business.rsp_generation_runs(release_id,server_env,generation_id,yrg_gen_id,instance,"
            + "content_revision,status,business_status,gate_result,production_date) VALUES (" + release(id)
            + ",'DEV','DEV-" + id + "'," + id + ",89,1,'DONE','COMPLETED','CLEAN'," + day + ");"
            + "INSERT INTO menu_promotion.eligibility VALUES (" + release(id)
            + ",'DEV','DEV-" + id + "','CERT-" + id + "',true,true,true,true)");
    }

    private static String release(int id) { return "'00000000-0000-0000-0000-00000000000" + id + "'::uuid"; }

    private static String schedule(Connection c, int id, String day) throws Exception {
        return scalar(c, "SELECT menu_promotion.schedule(" + release(id) + ",'DEV','RSP-" + id
            + "','DEV-" + id + "'," + id + ",89::smallint,'CERT-" + id + "','TRACE-" + id + "'," + day + ")");
    }

    private static String begin(Connection c, int id, int fence) throws Exception {
        return scalar(c, "SELECT menu_promotion.begin_merge(" + release(id) + "," + fence + ",1800)->>'outcome'");
    }

    private static String observe(Connection c, int id, int fence, String outcome) throws Exception {
        return scalar(c, "SELECT menu_promotion.record_merge(" + release(id) + "," + fence + "," + id + ",'" + outcome + "','{}'::jsonb,30)");
    }

    private static void expire(Connection c, int id) throws Exception {
        execute(c, "UPDATE menu_promotion.work SET lease_until=clock_timestamp()-interval '1 second' WHERE release_id=" + release(id));
    }

    private static void due(Connection c, int id) throws Exception {
        execute(c, "UPDATE menu_promotion.work SET next_action_at=clock_timestamp() WHERE release_id=" + release(id));
    }

    private static void execute(Connection c, String sql) throws Exception {
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    private static String scalar(Connection c, String sql) throws Exception {
        try (var statement = c.createStatement(); var rows = statement.executeQuery(sql)) {
            return rows.next() ? rows.getString(1) : null;
        }
    }

    private static void expect(String expected, String actual) {
        if (!Objects.equals(expected, actual)) {
            throw new AssertionError("Expected " + expected + ", got " + actual);
        }
    }
}
