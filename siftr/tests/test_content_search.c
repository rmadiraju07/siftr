#include "../include/siftr.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

static void write_file(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(fd >= 0);
    size_t length = strlen(text);
    size_t written = 0;
    while (written < length) {
        ssize_t n = write(fd, text + written, length - written);
        assert(n > 0);
        written += (size_t)n;
    }
    assert(close(fd) == 0);
}

static int result_has(const SiftrIndex *index, const SiftrResult *results,
                      size_t count, const char *name, int require_content) {
    for (size_t i = 0; i < count; i++) {
        const SiftrFile *file = &index->files[results[i].index];
        if (strcmp(file->name, name) == 0 &&
            (!require_content || results[i].content_score > 0)) {
            return 1;
        }
    }
    return 0;
}

int main(void) {
    char root[] = "/tmp/siftr-content-test-XXXXXX";
    assert(mkdtemp(root) != NULL);

    char settings[1024], named[1024], env[1024], credentials[1024];
    snprintf(settings, sizeof(settings), "%s/settings.c", root);
    snprintf(named, sizeof(named), "%s/api_key_configuration.md", root);
    snprintf(env, sizeof(env), "%s/.env", root);
    snprintf(credentials, sizeof(credentials), "%s/credentials.json", root);

    write_file(settings,
        "The API client reads its key from configuration during startup.\n");
    write_file(named, "# API key configuration\n");
    write_file(env, "API key configuration=should-not-be-indexed\n");
    write_file(credentials, "API key configuration=should-not-be-indexed\n");

    SiftrIndex index;
    siftr_index_init(&index);
    SiftrCrawlStats stats;
    assert(siftr_crawl(&index, root, &stats) == 0);
    assert(index.content_bytes > 0);

    SiftrResult *results = NULL;
    size_t count = 0;
    assert(siftr_search(&index, "API key configuration", &results, &count) == 0);

    assert(result_has(&index, results, count, "settings.c", 1));
    assert(result_has(&index, results, count, "api_key_configuration.md", 0));
    assert(!result_has(&index, results, count, ".env", 1));
    assert(!result_has(&index, results, count, "credentials.json", 1));

    free(results);
    results = NULL;
    count = 0;
    assert(siftr_search(&index, "startup", &results, &count) == 0);
    assert(result_has(&index, results, count, "settings.c", 1));

    free(results);
    results = NULL;
    count = 0;
    assert(siftr_search(&index, "no-such-siftr-test-term", &results, &count) == 0);
    assert(count == 0 && results == NULL);

    siftr_index_free(&index);
    unlink(settings);
    unlink(named);
    unlink(env);
    unlink(credentials);
    rmdir(root);

    puts("Siftr content-search tests passed.");
    return 0;
}
