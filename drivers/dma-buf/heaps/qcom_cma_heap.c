// SPDX-License-Identifier: GPL-2.0
/*
 * DMABUF CMA heap exporter
 * Copied from drivers/dma-buf/heaps/cma_heap.c as of commit b61614ec318a
 * ("dma-buf: heaps: Add CMA heap to dmabuf heaps")
 *
 * Copyright (C) 2012, 2019 Linaro Ltd.
 * Author: <benjamin.gaignard@linaro.org> for ST-Ericsson.
 * Copyright (c) 2020-2021, The Linux Foundation. All rights reserved.
 * Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
 */

#include <linux/cma.h>
#include <linux/device.h>
#include <linux/dma-buf.h>
#include <linux/dma-heap.h>
#include <linux/dma-map-ops.h>
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/highmem.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/scatterlist.h>
#include <linux/sched/signal.h>
#include <linux/list.h>
#include <linux/qcom_dma_heap.h>
#include <soc/qcom/secure_buffer.h>

#include "qcom_cma_heap.h"
#include "qcom_dma_heap_secure_utils.h"
#include "qcom_sg_ops.h"

struct cma_heap {
	struct cma *cma;
	/* max_align is in units of page_order, similar to CONFIG_CMA_ALIGNMENT */
	u32 max_align;
	bool uncached;
	u32 token;
	struct dma_heap *heap;
	struct list_head list;
};

static LIST_HEAD(secure_cma_heaps);
static DEFINE_MUTEX(secure_cma_lock);

struct cma_buffer {
	struct qcom_sg_buffer sg;
	int *vmids;
	u32 nr_vmids;
};

/* A failed reclaim must never return remote-owned pages to CMA. */
static bool cma_reclaim(struct cma_buffer *buffer)
{
	int hlos = VMID_HLOS;
	int perm = PERM_READ | PERM_WRITE | PERM_EXEC;
	int ret;

	ret = hyp_assign_table(&buffer->sg.sg_table, buffer->vmids, buffer->nr_vmids,
			       &hlos, &perm, 1);
	if (ret)
		pr_err_ratelimited("secure CMA: reclaim failed (%d), retaining %lu bytes\n",
				   ret, buffer->sg.len);
	else
		ClearPagePrivate(sg_page(buffer->sg.sg_table.sgl));
	return !ret;
}

static void cma_heap_free(struct qcom_sg_buffer *buffer)
{
	struct cma_heap *cma_heap;
	struct cma_buffer *allocation = container_of(buffer, struct cma_buffer, sg);
	unsigned long nr_pages = buffer->len >> PAGE_SHIFT;
	struct page *cma_pages = sg_page(buffer->sg_table.sgl);

	cma_heap = dma_heap_get_drvdata(buffer->heap);

	if (!allocation->vmids || cma_reclaim(allocation))
		cma_release(cma_heap->cma, cma_pages, nr_pages);
	sg_free_table(&buffer->sg_table);
	kfree(allocation->vmids);
	kfree(allocation);
}

static int cma_assign(struct cma_buffer *allocation, u32 token)
{
	struct qcom_sg_buffer *buffer = &allocation->sg;
	u32 hlos = VMID_HLOS;
	int *perms;
	int ret;

	ret = get_vmperm_from_ion_flags(token, &allocation->vmids, &perms, &allocation->nr_vmids);
	if (ret)
		return ret;
	buffer->vmperm = mem_buf_vmperm_alloc_staticvm(&buffer->sg_table,
			allocation->vmids, perms, allocation->nr_vmids, qcom_sg_release, buffer);
	if (IS_ERR(buffer->vmperm)) {
		ret = PTR_ERR(buffer->vmperm);
	} else {
		ret = hyp_assign_table(&buffer->sg_table, &hlos, 1, allocation->vmids,
				       perms, allocation->nr_vmids);
		if (ret)
			mem_buf_vmperm_free(buffer->vmperm);
		else
			SetPagePrivate(sg_page(buffer->sg_table.sgl));
	}
	kfree(perms);
	return ret;
}

static struct dma_buf *cma_allocate(struct dma_heap *heap, size_t len,
				    u32 fd_flags, u32 token)
{
	struct cma_heap *cma_heap;
	struct cma_buffer *allocation;
	struct qcom_sg_buffer *helper_buffer;
	DEFINE_DMA_BUF_EXPORT_INFO(exp_info);
	struct page *cma_pages;
	size_t size = PAGE_ALIGN(len);
	unsigned long nr_pages = size >> PAGE_SHIFT;
	unsigned long align = get_order(size);
	struct dma_buf *dmabuf;
	int ret = -ENOMEM;

	if (!size || size < len || size > UINT_MAX)
		return ERR_PTR(-EINVAL);
	cma_heap = dma_heap_get_drvdata(heap);

	if (align > cma_heap->max_align)
		align = cma_heap->max_align;

	allocation = kzalloc(sizeof(*allocation), GFP_KERNEL);
	if (!allocation)
		return ERR_PTR(-ENOMEM);

	helper_buffer = &allocation->sg;
	qcom_sg_buffer_init(helper_buffer);
	helper_buffer->heap = heap;
	helper_buffer->len = size;
	helper_buffer->uncached = cma_heap->uncached;
	helper_buffer->free = cma_heap_free;

	cma_pages = cma_alloc(cma_heap->cma, nr_pages, align, false);
	if (!cma_pages)
		goto free_buf;

	if (PageHighMem(cma_pages)) {
		unsigned long nr_clear_pages = nr_pages;
		struct page *page = cma_pages;

		while (nr_clear_pages > 0) {
			void *vaddr = kmap_local_page(page);

			memset(vaddr, 0, PAGE_SIZE);
			kunmap_local(vaddr);
			/*
			 * Avoid wasting time zeroing memory if the process
			 * has been killed by SIGKILL
			 */
			if (fatal_signal_pending(current))
				goto free_cma;

			page++;
			nr_clear_pages--;
		}
	} else {
		memset(page_address(cma_pages), 0, size);
	}

	ret = sg_alloc_table(&helper_buffer->sg_table, 1, GFP_KERNEL);
	if (ret)
		goto free_cma;

	sg_set_page(helper_buffer->sg_table.sgl, cma_pages, size, 0);

	if (helper_buffer->uncached) {
		ret = dma_map_sgtable(dma_heap_get_dev(heap), &helper_buffer->sg_table,
				      DMA_BIDIRECTIONAL, 0);
		if (ret)
			goto free_sgtable;
		dma_unmap_sgtable(dma_heap_get_dev(heap), &helper_buffer->sg_table,
				  DMA_BIDIRECTIONAL, 0);
	}

	if (token) {
		ret = cma_assign(allocation, token);
		if (ret) {
			if (ret == -EADDRNOTAVAIL) {
				pr_err_ratelimited("secure CMA: assignment uncertain, retaining %zu bytes\n", size);
				cma_pages = NULL;
			}
			goto free_sgtable;
		}
	} else {
		helper_buffer->vmperm = mem_buf_vmperm_alloc(&helper_buffer->sg_table,
						qcom_sg_release, helper_buffer);
		if (IS_ERR(helper_buffer->vmperm)) {
			ret = PTR_ERR(helper_buffer->vmperm);
			goto free_sgtable;
		}
	}

	/* create the dmabuf */
	exp_info.exp_name = dma_heap_get_name(heap);
	exp_info.size = helper_buffer->len;
	exp_info.flags = fd_flags;
	exp_info.priv = helper_buffer;
	dmabuf = qcom_dma_buf_export(&exp_info, &qcom_sg_buf_ops);
	if (IS_ERR(dmabuf)) {
		ret = PTR_ERR(dmabuf);
		if (token && !cma_reclaim(allocation))
			cma_pages = NULL;
		goto vmperm_release;
	}

	return dmabuf;

vmperm_release:
	mem_buf_vmperm_free(helper_buffer->vmperm);
free_sgtable:
	sg_free_table(&helper_buffer->sg_table);
free_cma:
	if (cma_pages)
		cma_release(cma_heap->cma, cma_pages, nr_pages);
free_buf:
	kfree(allocation->vmids);
	kfree(allocation);
	return ERR_PTR(ret);
}

static struct dma_buf *cma_heap_allocate(struct dma_heap *heap, unsigned long len,
					 u32 fd_flags, u64 heap_flags)
{
	struct cma_heap *cma_heap = dma_heap_get_drvdata(heap);

	return cma_allocate(heap, len, fd_flags, cma_heap->token);
}

struct dma_buf *qcom_secure_cma_heap_alloc(struct dma_heap *heap, size_t len, u32 token)
{
	struct cma_heap *cma_heap;

	if (!token || token == QCOM_DMA_HEAP_FLAG_CP_HLOS ||
	    (token & ~QCOM_DMA_HEAP_FLAGS_CP_MASK))
		return ERR_PTR(-EINVAL);

	/* Only heaps registered as secure CMA may accept per-allocation owners. */
	mutex_lock(&secure_cma_lock);
	list_for_each_entry(cma_heap, &secure_cma_heaps, list) {
		if (cma_heap->heap == heap) {
			mutex_unlock(&secure_cma_lock);
			return cma_allocate(heap, len, O_RDWR | O_CLOEXEC, token);
		}
	}
	mutex_unlock(&secure_cma_lock);
	return ERR_PTR(-ENODEV);
}
EXPORT_SYMBOL_GPL(qcom_secure_cma_heap_alloc);

static const struct dma_heap_ops cma_heap_ops = {
	.allocate = cma_heap_allocate,
};

static int __add_cma_heap(struct platform_heap *heap_data, void *data)
{
	struct cma_heap *cma_heap;
	struct dma_heap_export_info exp_info;
	struct dma_heap *heap;

	if (!heap_data->dev->cma_area) {
		pr_err("%s: CMA area for device uninitialized!\n", __func__);
		return -EINVAL;
	}

	cma_heap = kzalloc(sizeof(*cma_heap), GFP_KERNEL);
	if (!cma_heap)
		return -ENOMEM;

	cma_heap->cma = heap_data->dev->cma_area;
	cma_heap->max_align = CONFIG_CMA_ALIGNMENT;
	if (heap_data->max_align)
		cma_heap->max_align = heap_data->max_align;
	if (heap_data->type == HEAP_TYPE_SECURE_CMA) {
		if (!IS_ENABLED(CONFIG_QCOM_SECURE_BUFFER) || !heap_data->token ||
		    heap_data->token == QCOM_DMA_HEAP_FLAG_CP_HLOS ||
		    (heap_data->token & ~QCOM_DMA_HEAP_FLAGS_CP_MASK)) {
			kfree(cma_heap);
			return -EINVAL;
		}
		cma_heap->token = heap_data->token;
	}
	cma_heap->uncached = heap_data->is_uncached || cma_heap->token;

	exp_info.name = heap_data->name;
	exp_info.ops = &cma_heap_ops;
	exp_info.priv = cma_heap;

	heap = dma_heap_add(&exp_info);
	if (IS_ERR(heap)) {
		int ret = PTR_ERR(heap);

		kfree(cma_heap);
		return ret;
	}

	if (cma_heap->uncached)
		dma_coerce_mask_and_coherent(dma_heap_get_dev(heap),
					     DMA_BIT_MASK(64));

	if (cma_heap->token) {
		cma_heap->heap = heap;
		mutex_lock(&secure_cma_lock);
		list_add_tail(&cma_heap->list, &secure_cma_heaps);
		mutex_unlock(&secure_cma_lock);
	}
	return 0;
}

int qcom_add_cma_heap(struct platform_heap *heap_data)
{
	return __add_cma_heap(heap_data, NULL);
}
