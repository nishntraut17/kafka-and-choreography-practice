package com.kafka_choreography_saga.order_service.dto;

import lombok.Data;
import java.math.BigDecimal;

@Data
public class OrderRequest {
    private Long customerId;
    private BigDecimal totalAmount;
}
