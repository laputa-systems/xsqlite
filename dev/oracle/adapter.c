#define _POSIX_C_SOURCE 200809L

#include <sqlite3.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_LINE 1048576
#define MAX_CONNS 32
#define MAX_CONN_NAME 64
#define MAX_FIELDS 4096
#define MAX_VALUES 2048

enum value_kind {
    VALUE_NULL,
    VALUE_INT,
    VALUE_FLOAT,
    VALUE_TEXT,
    VALUE_BLOB
};

struct value {
    enum value_kind kind;
    sqlite3_int64 integer;
    double real;
    unsigned char *bytes;
    size_t length;
};

struct connection {
    char name[MAX_CONN_NAME + 1];
    sqlite3 *db;
};

static struct connection connections[MAX_CONNS];
static int connection_count;

static _Noreturn void fail(const char *message)
{
    fprintf(stderr, "adapter: %s\n", message);
    exit(1);
}

static void *xmalloc(size_t n)
{
    void *p = malloc(n == 0 ? 1 : n);
    if (p == NULL) {
        fail("out of memory");
    }
    return p;
}

static int hex_value(int c)
{
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    return -1;
}

static void print_hex(const unsigned char *data, size_t length)
{
    size_t i;
    for (i = 0; i < length; i++) {
        printf("%02x", (unsigned int)data[i]);
    }
}

static unsigned char *decode_hex(const char *text, size_t *out_length)
{
    size_t length = strlen(text);
    size_t i;
    unsigned char *out;
    if ((length % 2) != 0) {
        fail("odd hex length");
    }
    out = xmalloc(length / 2 + 1);
    for (i = 0; i < length; i += 2) {
        int high = hex_value((unsigned char)text[i]);
        int low = hex_value((unsigned char)text[i + 1]);
        if (high < 0 || low < 0) {
            fail("invalid hex digit");
        }
        out[i / 2] = (unsigned char)((high << 4) | low);
    }
    out[length / 2] = '\0';
    *out_length = length / 2;
    return out;
}

static char input_line[MAX_LINE + 1];

static char *read_line(size_t *out_length)
{
    size_t n = 0;
    int ch;
    while ((ch = fgetc(stdin)) != EOF) {
        if (ch == '\0') {
            fail("NUL byte in input line");
        }
        if (ch == '\r') {
            fail("carriage return in input line");
        }
        if (ch == '\n') {
            input_line[n] = '\0';
            *out_length = n;
            return input_line;
        }
        if (n >= MAX_LINE) {
            fail("input line too long");
        }
        input_line[n++] = (char)ch;
    }
    if (ferror(stdin)) {
        fail("read error");
    }
    if (n > 0) {
        fail("unterminated input line");
    }
    return NULL;
}

static int split_fields(char *line, size_t length, char **fields, int max_fields)
{
    int count = 0;
    char *cursor = line;
    if (length == 0) {
        return 0;
    }
    for (;;) {
        char *tab;
        if (count >= max_fields) {
            fail("too many fields");
        }
        fields[count++] = cursor;
        tab = strchr(cursor, '\t');
        if (tab == NULL) {
            break;
        }
        *tab = '\0';
        cursor = tab + 1;
    }
    return count;
}

static int valid_connection_name(const char *name)
{
    size_t length = strlen(name);
    size_t i;
    if (length == 0 || length > MAX_CONN_NAME) {
        return 0;
    }
    for (i = 0; i < length; i++) {
        unsigned char c = (unsigned char)name[i];
        if (c <= 0x20 || c > 0x7e) {
            return 0;
        }
    }
    return 1;
}

static int find_connection(const char *name)
{
    int i;
    for (i = 0; i < connection_count; i++) {
        if (strcmp(connections[i].name, name) == 0) {
            return i;
        }
    }
    return -1;
}

static sqlite3 *require_connection(const char *name)
{
    int index = find_connection(name);
    if (index < 0) {
        fail("unknown connection");
    }
    return connections[index].db;
}

static void print_error(int primary, int extended, const char *message)
{
    printf("err\t%d\t%d\t", primary, extended);
    print_hex((const unsigned char *)message, strlen(message));
    putchar('\n');
}

static void print_sqlite_error(sqlite3 *db, int fallback)
{
    int extended = db != NULL ? sqlite3_extended_errcode(db) : fallback;
    int primary = extended & 0xff;
    const char *message = db != NULL ? sqlite3_errmsg(db) : sqlite3_errstr(fallback);
    print_error(primary, extended, message);
}

static int parse_int64(const char *text, sqlite3_int64 *out)
{
    size_t length = strlen(text);
    size_t i = 0;
    int negative = 0;
    uint64_t magnitude = 0;
    uint64_t limit;
    if (length == 0) {
        return 0;
    }
    if (text[0] == '-') {
        negative = 1;
        i = 1;
        if (length == 1) {
            return 0;
        }
    }
    limit = negative ? 9223372036854775808ULL : 9223372036854775807ULL;
    for (; i < length; i++) {
        unsigned char c = (unsigned char)text[i];
        unsigned int digit;
        if (c < '0' || c > '9') {
            return 0;
        }
        digit = (unsigned int)(c - '0');
        if (magnitude > (limit - digit) / 10) {
            return 0;
        }
        magnitude = magnitude * 10 + digit;
    }
    if (negative) {
        if (magnitude == 9223372036854775808ULL) {
            *out = (-9223372036854775807LL - 1);
        } else {
            *out = -(sqlite3_int64)magnitude;
        }
    } else {
        *out = (sqlite3_int64)magnitude;
    }
    return 1;
}

static int parse_float_bits(const char *text, double *out)
{
    uint64_t bits = 0;
    size_t i;
    if (strlen(text) != 16) {
        return 0;
    }
    for (i = 0; i < 16; i++) {
        int digit = hex_value((unsigned char)text[i]);
        if (digit < 0) {
            return 0;
        }
        bits = (bits << 4) | (uint64_t)digit;
    }
    memcpy(out, &bits, sizeof(bits));
    return 1;
}

static int parse_value(const char *field, struct value *out)
{
    size_t length = strlen(field);
    out->kind = VALUE_NULL;
    out->integer = 0;
    out->real = 0.0;
    out->bytes = NULL;
    out->length = 0;
    if (length == 0) {
        return 0;
    }
    if (field[0] == 'n') {
        return length == 1;
    }
    if (field[0] == 'i') {
        if (!parse_int64(field + 1, &out->integer)) {
            return 0;
        }
        out->kind = VALUE_INT;
        return 1;
    }
    if (field[0] == 'f') {
        if (!parse_float_bits(field + 1, &out->real)) {
            return 0;
        }
        out->kind = VALUE_FLOAT;
        return 1;
    }
    if (field[0] == 't' || field[0] == 'b') {
        size_t decoded = 0;
        unsigned char *bytes = decode_hex(field + 1, &decoded);
        bytes[decoded] = '\0';
        out->bytes = bytes;
        out->length = decoded;
        out->kind = field[0] == 't' ? VALUE_TEXT : VALUE_BLOB;
        return 1;
    }
    return 0;
}

static void free_values(struct value *values, int count)
{
    int i;
    for (i = 0; i < count; i++) {
        free(values[i].bytes);
    }
    free(values);
}

static int bind_value(sqlite3_stmt *statement, int index, const struct value *value)
{
    switch (value->kind) {
        case VALUE_NULL:
            return sqlite3_bind_null(statement, index);
        case VALUE_INT:
            return sqlite3_bind_int64(statement, index, value->integer);
        case VALUE_FLOAT:
            return sqlite3_bind_double(statement, index, value->real);
        case VALUE_TEXT:
            return sqlite3_bind_text(statement, index, (const char *)value->bytes,
                                     (int)value->length, SQLITE_TRANSIENT);
        case VALUE_BLOB:
            return sqlite3_bind_blob(statement, index, value->bytes,
                                     (int)value->length, SQLITE_TRANSIENT);
    }
    return SQLITE_MISUSE;
}

static void print_column(sqlite3_stmt *statement, int column)
{
    switch (sqlite3_column_type(statement, column)) {
        case SQLITE_NULL:
            fputc('n', stdout);
            break;
        case SQLITE_INTEGER:
            printf("i%lld", (long long)sqlite3_column_int64(statement, column));
            break;
        case SQLITE_FLOAT: {
            double value = sqlite3_column_double(statement, column);
            uint64_t bits;
            memcpy(&bits, &value, sizeof(bits));
            printf("f%016llx", (unsigned long long)bits);
            break;
        }
        case SQLITE_TEXT: {
            const unsigned char *text = sqlite3_column_text(statement, column);
            int length = sqlite3_column_bytes(statement, column);
            fputc('t', stdout);
            if (text != NULL && length > 0) {
                print_hex(text, (size_t)length);
            }
            break;
        }
        case SQLITE_BLOB: {
            const unsigned char *blob = (const unsigned char *)sqlite3_column_blob(statement, column);
            int length = sqlite3_column_bytes(statement, column);
            fputc('b', stdout);
            if (blob != NULL && length > 0) {
                print_hex(blob, (size_t)length);
            }
            break;
        }
        default:
            fail("unknown sqlite column type");
    }
}

static void op_open(const char *name, const char *path_hex, const char *mode)
{
    int flags = 0;
    int rc;
    sqlite3 *db = NULL;
    unsigned char *path;
    size_t path_length = 0;
    if (!valid_connection_name(name)) {
        fail("invalid connection name");
    }
    if (find_connection(name) >= 0) {
        fail("connection already open");
    }
    if (connection_count >= MAX_CONNS) {
        fail("too many connections");
    }
    if (strcmp(mode, "ro") == 0) {
        flags = SQLITE_OPEN_READONLY;
    } else if (strcmp(mode, "rw") == 0) {
        flags = SQLITE_OPEN_READWRITE;
    } else if (strcmp(mode, "rwc") == 0) {
        flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
    } else {
        fail("invalid open mode");
    }
    path = decode_hex(path_hex, &path_length);
    if (path_length == 0) {
        fail("empty path");
    }
    if (memchr(path, '\0', path_length) != NULL) {
        fail("NUL byte in path");
    }
    rc = sqlite3_open_v2((const char *)path, &db, flags, NULL);
    free(path);
    if (rc != SQLITE_OK) {
        int extended = db != NULL ? sqlite3_extended_errcode(db) : rc;
        int primary = extended & 0xff;
        const char *message = db != NULL ? sqlite3_errmsg(db) : sqlite3_errstr(rc);
        print_error(primary, extended, message);
        if (db != NULL) {
            sqlite3_close(db);
        }
        return;
    }
    strcpy(connections[connection_count].name, name);
    connections[connection_count].db = db;
    connection_count++;
}

static void op_close(const char *name)
{
    int index = find_connection(name);
    int rc;
    if (index < 0) {
        fail("unknown connection");
    }
    rc = sqlite3_close(connections[index].db);
    if (rc != SQLITE_OK) {
        print_sqlite_error(connections[index].db, rc);
        return;
    }
    connection_count--;
    if (index != connection_count) {
        connections[index] = connections[connection_count];
    }
}

static void op_exec(const char *name, const char *sql_hex, char **value_fields, int value_count)
{
    sqlite3 *db = require_connection(name);
    unsigned char *sql;
    size_t sql_length = 0;
    struct value *values = NULL;
    int i;
    const char *tail;
    int remaining;
    int first = 1;
    int saw_statement = 0;
    int aborted = 0;

    if (value_count > MAX_VALUES) {
        fail("too many values");
    }
    sql = decode_hex(sql_hex, &sql_length);
    if (sql_length > 0x7fffffffU) {
        fail("SQL too long");
    }
    if (value_count > 0) {
        values = xmalloc(sizeof(*values) * (size_t)value_count);
        memset(values, 0, sizeof(*values) * (size_t)value_count);
        for (i = 0; i < value_count; i++) {
            if (!parse_value(value_fields[i], &values[i])) {
                free_values(values, value_count);
                free(sql);
                fail("malformed value");
            }
        }
    }

    tail = (const char *)sql;
    remaining = (int)sql_length;
    while (remaining > 0) {
        sqlite3_stmt *statement = NULL;
        const char *next = NULL;
        const char *after;
        int next_remaining;
        int rc;

        rc = sqlite3_prepare_v2(db, tail, remaining, &statement, &next);
        if (rc != SQLITE_OK) {
            print_sqlite_error(db, rc);
            aborted = 1;
            break;
        }
        if (statement == NULL) {
            break;
        }
        saw_statement = 1;
        after = next != NULL ? next : tail + remaining;
        next_remaining = next != NULL ? (int)(remaining - (next - tail)) : 0;

        if (first) {
            int parameter_count = sqlite3_bind_parameter_count(statement);
            if (parameter_count != value_count) {
                sqlite3_finalize(statement);
                free_values(values, value_count);
                free(sql);
                fail("binding count mismatch");
            }
            for (i = 0; i < value_count; i++) {
                rc = bind_value(statement, i + 1, &values[i]);
                if (rc != SQLITE_OK) {
                    print_sqlite_error(db, rc);
                    aborted = 1;
                    break;
                }
            }
            if (aborted) {
                sqlite3_finalize(statement);
                break;
            }
        }

        {
            int column_count = sqlite3_column_count(statement);
            int col;
            printf("cols");
            for (col = 0; col < column_count; col++) {
                const char *column_name = sqlite3_column_name(statement, col);
                if (column_name == NULL) {
                    column_name = "";
                }
                fputc('\t', stdout);
                print_hex((const unsigned char *)column_name, strlen(column_name));
            }
            putchar('\n');

            for (;;) {
                rc = sqlite3_step(statement);
                if (rc == SQLITE_ROW) {
                    printf("row");
                    for (col = 0; col < column_count; col++) {
                        fputc('\t', stdout);
                        print_column(statement, col);
                    }
                    putchar('\n');
                } else if (rc == SQLITE_DONE) {
                    printf("done\t%lld\t%lld\n",
                           (long long)sqlite3_changes64(db),
                           (long long)sqlite3_last_insert_rowid(db));
                    break;
                } else {
                    print_sqlite_error(db, rc);
                    aborted = 1;
                    break;
                }
            }
        }

        sqlite3_finalize(statement);
        if (aborted) {
            break;
        }
        first = 0;
        tail = after;
        remaining = next_remaining;
    }

    if (!aborted && !saw_statement && value_count > 0) {
        free_values(values, value_count);
        free(sql);
        fail("binding count mismatch");
    }
    free_values(values, value_count);
    free(sql);
}

int main(void)
{
    for (;;) {
        size_t length = 0;
        char *line = read_line(&length);
        char *fields[MAX_FIELDS];
        int field_count;
        const char *op;
        if (line == NULL) {
            break;
        }
        field_count = split_fields(line, length, fields, MAX_FIELDS);
        if (field_count < 1) {
            fail("empty input line");
        }
        op = fields[0];
        if (strcmp(op, "open") == 0) {
            if (field_count != 4) {
                fail("open expects three fields");
            }
            op_open(fields[1], fields[2], fields[3]);
        } else if (strcmp(op, "close") == 0) {
            if (field_count != 2) {
                fail("close expects one field");
            }
            op_close(fields[1]);
        } else if (strcmp(op, "exec") == 0) {
            if (field_count < 3) {
                fail("exec expects connection and SQL");
            }
            op_exec(fields[1], fields[2], &fields[3], field_count - 3);
        } else {
            fail("unknown op");
        }
        printf("end\n");
        if (fflush(stdout) != 0) {
            fail("output error");
        }
    }
    while (connection_count > 0) {
        connection_count--;
        if (sqlite3_close(connections[connection_count].db) != SQLITE_OK) {
            fail("close failed at end of input");
        }
    }
    if (fflush(stdout) != 0) {
        fail("output error");
    }
    return 0;
}
