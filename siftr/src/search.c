#include "../include/siftr.h"

#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <stdint.h>

static inline unsigned char siftr_fold(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (unsigned char)(c + 32) : c;
}

/*
 * Scores `text` against an already-lowercased query in a single linear pass.
 * Returns 0 if the query does not occur in `text`.
 *
 *   1000        text equals the query (case-insensitive)
 *   100         query occurs somewhere
 *   +300        ...at the very start of the text
 *   +200        ...right after a separator ('_' '-' ' ' '.' '/')
 *   +50         ...at the very end of the text
 */
static int siftr_score(
    const char *text,
    size_t text_length,
    const unsigned char *query,
    size_t query_length
) {
    if (query_length == 0 || query_length > text_length) {
        return 0;
    }

    const unsigned char *t = (const unsigned char *)text;
    const unsigned char first = query[0];
    const size_t last_start = text_length - query_length;
    int best_score = 0;

    for (size_t i = 0; i <= last_start; i++) {
        if (siftr_fold(t[i]) != first) {
            continue;
        }

        size_t j = 1;

        while (j < query_length &&
               siftr_fold(t[i + j]) == query[j]) {
            j++;
        }

        if (j != query_length) {
            continue;
        }

        if (query_length == text_length) {
            return 1000;
        }

        int score = 100;

        if (i == 0) {
            score += 300;
        } else {
            unsigned char previous = t[i - 1];

            if (previous == '_' || previous == '-' ||
                previous == ' ' || previous == '.' ||
                previous == '/') {
                score += 200;
            }
        }

        if (i + query_length == text_length) {
            score += 50;
        }

        if (score > best_score) {
            best_score = score;
        }
    }

    return best_score;
}

static int siftr_result_compare(const void *a, const void *b) {
    const SiftrResult *first = a;
    const SiftrResult *second = b;

    if (first->score > second->score) {
        return -1;
    }

    if (first->score < second->score) {
        return 1;
    }

    if (first->index < second->index) {
        return -1;
    }

    if (first->index > second->index) {
        return 1;
    }

    return 0;
}

int siftr_search(
    const SiftrIndex *index,
    const char *query,
    SiftrResult **results,
    size_t *result_count
) {
    if (index == NULL || query == NULL ||
        results == NULL || result_count == NULL) {
        return -1;
    }

    *results = NULL;
    *result_count = 0;

    if (query[0] == '\0' || index->count == 0) {
        return 0;
    }

    if (index->count > SIZE_MAX / sizeof(SiftrResult)) {
        return -1;
    }

    SiftrResult *matches = malloc(
        index->count * sizeof(SiftrResult)
    );

    if (matches == NULL) {
        return -1;
    }

    size_t query_length = strlen(query);
    unsigned char *query_lower = malloc(query_length + 1);

    if (query_lower == NULL) {
        free(matches);
        return -1;
    }

    for (size_t i = 0; i < query_length; i++) {
        query_lower[i] = siftr_fold((unsigned char)query[i]);
    }

    query_lower[query_length] = '\0';

    size_t match_count = 0;

    for (size_t i = 0; i < index->count; i++) {
        const SiftrFile *file = &index->files[i];

        if (file->name == NULL || file->path == NULL) {
            continue;
        }

        int name_score = siftr_score(
            file->name, strlen(file->name), query_lower, query_length
        );
        int path_score = siftr_score(
            file->path, strlen(file->path), query_lower, query_length
        );

        if (name_score == 0 && path_score == 0) {
            continue;
        }

        int score = name_score;

        if (path_score > score) {
            score = path_score;
        }

        if (name_score > 0 && path_score > 0) {
            score += 50;
        }

        matches[match_count].index = i;
        matches[match_count].score = score;

        match_count++;
    }

    free(query_lower);

    if (match_count == 0) {
        free(matches);
        return 0;
    }

    qsort(
        matches,
        match_count,
        sizeof(SiftrResult),
        siftr_result_compare
    );

    *results = matches;
    *result_count = match_count;

    return 0;
}